import Foundation
import Observation

/// 直连小米云端的门面：持有登录会话，串联认证、传输、拉取与映射。
/// 对应 Python 端 `MiFit` 外观；结果直接产出可写入健康库的 `SwimWorkout` 列表。
@Observable
final class MiBridge {
    static let shared = MiBridge()

    enum SignInState: Equatable {
        case idle
        case polling      // 已申请二维码，后台长轮询悬挂等待批准
        case signedIn
        case failed
    }

    private(set) var session: MiSession?
    private(set) var signInState: SignInState = .idle
    private(set) var signInError: String?

    private var pendingChallenge: MiAuth.QrChallenge?
    private var pendingDeviceId: String?
    private var pollTask: Task<Void, Never>?

    private init() {
        session = MiSessionStore.load()
    }

    var isLoggedIn: Bool { session?.isValid ?? false }

    // MARK: - 登录

    /// 申请二维码挑战，并立即在后台发起长轮询悬挂等待批准（对齐官方 SDK / Python `login_qr`）。
    /// 返回登录链接与二维码载荷交给 UI 展示。
    func beginSignIn() async throws -> (loginUrl: String, qrPayload: String) {
        // 若上一次申请的长轮询仍在悬挂，先取消，避免两个轮询同时等待、结果互相覆盖。
        pollTask?.cancel()
        pollTask = nil
        pendingChallenge = nil
        pendingDeviceId = nil

        let deviceId = MiAuth.newDeviceId()
        let challenge = try await MiAuth.requestQrLogin(deviceId: deviceId)
        pendingChallenge = challenge
        pendingDeviceId = deviceId
        signInError = nil
        signInState = .polling
        pollTask = Task { await runPoll() }
        return (challenge.loginUrl, challenge.qrPayload)
    }

    /// 等待后台悬挂的长轮询完成；批准成功则会话已写入 Keychain。
    func waitForApproval() async throws {
        await pollTask?.value
        if signInState == .signedIn { return }
        throw MiError.auth(signInError ?? "登录未完成，请重试。")
    }

    /// 后台长轮询 → STS 交换 → 持久化。
    private func runPoll() async {
        guard let challenge = pendingChallenge, let deviceId = pendingDeviceId else {
            signInState = .failed
            signInError = "尚未发起登录，请先申请二维码。"
            return
        }
        do {
            let result = try await MiAuth.pollQrLogin(challenge, deviceId: deviceId)
            let renewed = try await MiAuth.exchangeSts(result, deviceId: deviceId)
            MiSessionStore.save(renewed)
            session = renewed
            signInState = .signedIn
            pendingChallenge = nil
            pendingDeviceId = nil
        } catch {
            signInError = (error as? MiError)?.errorDescription ?? error.localizedDescription
            signInState = .failed
        }
    }

    /// 用户取消扫码：终止悬挂的长轮询，回到空闲态（不影响已保存的会话）。
    func cancelSignIn() {
        pollTask?.cancel()
        pollTask = nil
        pendingChallenge = nil
        pendingDeviceId = nil
        if signInState != .signedIn {
            signInState = .idle
            signInError = nil
        }
    }

    func signOut() {
        pollTask?.cancel()
        pollTask = nil
        MiSessionStore.clear()
        session = nil
        pendingChallenge = nil
        pendingDeviceId = nil
        signInState = .idle
        signInError = nil
    }

    // MARK: - 拉取

    /// 拉取日期窗口内的游泳记录，映射为待写入列表。
    func fetchSwimWorkouts(start: Date, end: Date) async throws -> [SwimWorkout] {
        guard let session else {
            throw MiError.auth("尚未登录小米账号。")
        }
        let transport = makeTransport(session: session)
        let client = MiClient(transport: transport)

        let startEpoch = Int(start.timeIntervalSince1970)
        let endEpoch = Int(end.timeIntervalSince1970)

        let rows = try await client.workouts(startEpoch: startEpoch, endEpoch: endEpoch)
        let heartRate = try await client.heartRate(startEpoch: startEpoch, endEpoch: endEpoch)
        var workouts = MiMapper.map(rows: rows, heartRate: heartRate)

        // 逐条尝试拉取 RECORD：成功则用秒级心率 + 逐趟分段补强；任一失败保留分钟级回退。
        // 注意：同一账号下多条记录可能共享同一个 sid（did），因此不能用 sid 反查 workout，
        // 必须按唯一的开始时间 epoch 匹配。
        for row in rows {
            guard let startEpoch = MiClient.int(row.value["start_time"]),
                  let idx = workouts.firstIndex(where: { workout in
                      guard let start = BridgeDate.parse(workout.workout.startAt) else { return false }
                      return Int(start.timeIntervalSince1970) == startEpoch
                  }) else { continue }
            do {
                guard let record = try await client.fetchSwimRecord(row: row) else {
                    workouts[idx].notes = ["RECORD 文件不存在（服务端未返回 obj_key）；已回退分钟级心率。"]
                    continue
                }
                workouts[idx] = MiMapper.enrich(workout: workouts[idx], record: record)
            } catch {
                workouts[idx].notes = ["RECORD 补强失败：\(error.localizedDescription)；已回退分钟级心率。"]
            }
        }
        return workouts
    }

    // MARK: - 传输构造

    private func makeTransport(session: MiSession) -> MiTransport {
        MiTransport(session: session) { [weak self] old in
            let renewed = try await MiAuth.renew(old)
            MiSessionStore.save(renewed)
            self?.session = renewed
            return renewed
        }
    }
}
