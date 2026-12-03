# iOS 直连小米云端 · Swift 移植设计（方案 A）

目标：去掉 Mac 中转，在 iPhone 上的 MiToHealthBridge 内直接登录小米账号、拉取游泳记录、核对后写入健康库。取数逻辑从 Python `mifit` 库移植到 Swift，复用现有 HealthKit 写入链路与 `SwimWorkout` 模型。

> **状态（2026-12-02）：已全部打通并在真机验收。** 扫码登录 → STS 换令牌 → 拉取近 30 天游泳 → 核对基线 → 写入健康库，全链路在 iPhone 上独立完成，Mac 中转不再需要。联调中修掉的关键问题与结论见 §7「真机联调进展」。
>
> 移植中最重要的一条经验：**iOS 上凡是值可能含 base64（`+ / =`）的查询参数，都不能经 `URLComponents.queryItems` 往返**——它会把 `+` 解成空格再编码，导致服务端签名/授权校验失败。应改为对原始查询串做完整百分号编码后拼接，与 Python `requests` 的 `params=` 行为一致。

## 1. 总体结构

```
App UI
 └─ MiClient（门面）
     ├─ MiAuth      扫码登录 / STS 交换 / passToken 续期
     ├─ MiTransport  签名加密 GET、分页、401 续期钩子
     ├─ MiSession   会话模型 + Keychain 持久化
     └─ MiCrypto     RC4 / SHA1 / SHA256 / nonce / 签名 / 加解密
MiMapper：云端 raw dict → 现有 SwimWorkout（喂给 ImportManager.drafts）
```

- 会话令牌存 Keychain（不写文件）；`serviceToken / ssecurity / passToken` 不落日志、不进异常文案。
- 复用现有 `ImportManager.load(data:)` 的解码与写入编排；直连拉到的记录直接构造 `[SwimWorkout]` 装入 `drafts`，跳过文件 App 中转。

## 2. Python → Swift 模块对应

| Python（mifit 库） | Swift 文件 | 职责 |
|---|---|---|
| `crypto.py` | `Sources/MiCloud/MiCrypto.swift` | RC4(丢弃 1024 字节密钥流)、base64、SHA1/SHA256、nonce、signed_nonce、请求签名、参数加密、响应解密 |
| `auth/session.py` | `Sources/MiCloud/MiSession.swift` | 会话模型、`isValid`/`canRenew`、Keychain 读写、Codable |
| `auth/qr.py` | `Sources/MiCloud/MiAuth.swift` | 设备 ID、申请二维码、长轮询、登录结果解析、STS 交换 |
| `auth/renew.py` | `Sources/MiCloud/MiAuth.swift` | passToken 续期（不跟随重定向） |
| `region.py` | `Sources/MiCloud/MiRegion.swift` | 域名/路径/SID、地区表、regionalize |
| `transport.py` | `Sources/MiCloud/MiTransport.swift` | 组 URL、签名加密、Cookie/region_tag 头、401 续期一次、分页游标 |
| `domains/workouts.py`、`heart_rate.py`、`raw_window.py` | `Sources/MiCloud/MiClient.swift` | 运动记录与心率拉取、窗口过滤、value 二次 JSON 解码 |
| `export_swim.py` `map_workout` | `Sources/MiCloud/MiMapper.swift` | raw → `SwimWorkout`，心率序列按时间窗匹配，Apple 区间预览 |

## 3. 已核实的接口与字段

### 3.1 端点

| 用途 | 方法 | 端点（`app/v1/` 下） | 请求参数 | 列表键 |
|---|---|---|---|---|
| 运动记录 | GET | `data/get_sport_records_by_time` | `start_time=start-1`、`end_time`、`reverse=true`、`limit=50` | `sport_records` |
| 心率序列 | GET | `data/get_fitness_data_by_time` | `key=heart_rate`、`start_time=start-86400`、`end_time`、`reverse=true` | `data_list` |

- 账号域：`https://account.xiaomi.com`；健康域：`https://hlth.io.mi.com/`（非 cn 地区域名加 `<region>.` 前缀）；SID=`miothealth`。
- 心率请求提前一天（86400s）取，再按外层 `time` 过滤回窗口，避免首桶被服务端整桶丢弃。

### 3.2 游泳记录判定与字段

- 游泳：`proto_type == 9`（同时 `sport_type == 9`）。
- 一条游泳 raw 的已核实键：`start_time`、`end_time`、`duration`、`distance`、`calories`(主动卡)、`total_cal`、`avg_hrm`、`max_hrm`、`min_hrm`、`avg_pace`、`max_pace`、`min_pace`、`turn_count`(趟数)、`stroke_count`、`avg_stroke_frequency`、`max_stroke_freq`、`avg_swolf`、`best_swolf`、`main_posture`(主泳姿 code)、`pool_width`(池长,0 表示未给)、`timezone`(刻钟偏移,×900)、`main_posture`、`hrm_warm_up/fat_burning/aerobic/anaerobic/extreme_duration`、`train_effect`、`anaerobic_train_effect`、`train_load`、`recover_time`、`vitality`、`training_experience`。
- 心率行 `value` 是 JSON 字符串，解码后 `{time, bpm, type}`。
- 主泳姿 code：1 蛙泳、2 自由泳、3 仰泳、4 蝶泳、5 混合；映射到现有 `Stroke`。

### 3.3 加密签名口径（与 Python 逐字对齐）

- `nonce`：8 随机字节 + 大端 int32(分钟数)，base64。
- `signed_nonce = b64(SHA256(b64decode(ssecurity) + b64decode(nonce)))`。
- 请求签名：`b64(SHA1("METHOD&path&" + 排序后 "k=v" … + "&" + signed_nonce))`。
- 参数：先算明文 `rc4_hash__` 签名；按键排序用一把连续 RC4（key=signed_nonce 解码 32 字节，丢弃前 1024 字节密钥流）加密各值为 base64；再对加密后参数算 `signature`，附 `_nonce`。
- 响应体：base64 解码 → RC4 解密 → UTF-8 → JSON。

## 4. 会话与续期

- `MiSession` 字段：`userId`、`cUserId`、`serviceToken`、`ssecurity`、`region`、`createdAt`、`extraCookies`、`passToken`、`deviceId`、`renewedAt`。
- 持久化：Keychain（账号名 `com.example.mitohealthbridge.misession`）；读取失败/无有效会话 → 走登录。
- 401：传输层用 passToken 续期一次，新会话覆盖内存与 Keychain；续期返回同 token 或再 401 则判定签名被拒，提示重新登录。

## 5. UI 接入点（ContentView）

- 顶部新增「小米账号」区：未登录显示「扫码登录」；已登录显示账号/地区与「退出登录」。
- 新增「从小米拉取」按钮：可选起止日期（默认近 30 天）→ `MiClient.fetchWorkouts(start:end:)` → `MiMapper` 转 `[SwimWorkout]` → 装入 `ImportManager.drafts`，复用现有核对/去重/写入流程。
- 登录二维码：申请挑战后取 `qr` 字段（二维码图片 URL 则加载成图；同时保留 `loginUrl` 可点击兜底）；长轮询等待批准；若服务端要求安全确认（`securityStatus != 0`），展示 `notificationUrl`。
- 现有「导入 JSON」入口保留，作为离线/兜底通道。

## 6. 风险与待真机验证项

1. **登录风控**：iOS URLSession 直接走账号 SDK 等价接口，可能触发安全确认或设备校验；需真机扫码实测。
2. **Cookie 与重定向**：STS 与续期不跟随重定向，需手动解析 `Set-Cookie`；URLSession 默认 cookie 桶可能跨域丢 cookie，需按响应头手工提取。
3. **`Extension-Pragma` 头**：登录结果在 JSON 缺失 `ssecurity/nonce` 时从该头回退解析。
4. **地区**：国内账号 `region=cn`；海外账号需地区表与域名前缀，首版先覆盖 cn，其余保留映射。
5. **私有协议变更**：签名/加密/端点随小米 App 版本可能调整；算法已对照上游参考实现锁定，变更时需重新对齐。
6. **ATS**：账号与健康域均为 HTTPS，默认 ATS 应放行；若出现明文域名再补 Info.plist 例外。

## 7. 分期交付与实现状态

- **P1 纯算法层**：`MiCrypto` + `MiRegion` + `MiSession`(Keychain)；✅ 已落地。RC4/SHA1/SHA256/nonce/签名/加解密已用 Python 固定向量离线比对通过（`data`、`rc4_hash__`、`signature`、响应解密一致）。
- **P2 传输与拉取**：`MiTransport` + `MiClient`；✅ 已落地编译通过。接入已有会话拉取记录与心率。
- **P3 登录闭环**：`MiAuth` 扫码/STS/续期 + `MiHTTP` + `MiBridge` 门面；✅ 真机扫码登录、STS 换令牌、Keychain 持久化已实测通过。
- **P4 映射与联调**：`MiMapper`、ContentView 拉取按钮与登录弹窗；✅ 真机端到端打通：拉取 3 条游泳与 Mac 导出基线一致，写入健康库核对通过。

### 已修正（真机联调前自查）

- **二维码载荷**：服务端 `qr` 字段只是二维码图片地址；弹窗二维码编码 **`loginUrl`**（详见下方「二维码字段口径」修正）。
- **禁止重定向**：`MiHTTP` 支持 `allowRedirects` 开关；STS 交换与 serviceLogin 续期走禁重定向会话，读取首跳 `Set-Cookie` 取服务令牌（对齐 Python `allow_redirects=False`）。delegate 回调传 `nil` 即取消重定向。

### 待真机验证清单

1. 扫码申请 → 二维码展示 → 批准后换到服务令牌并写入 Keychain。
2. 会话 401 时 passToken 续期是否生效；续期失败是否正确提示重新登录。
3. 拉取近 30 天记录，游泳条数、距离/时长/能量/心率点数与 Mac 端 `exports/swim_*.json` 一致。
4. 直连装入的记录走现有 HealthKit 写入链路，圆环/区间渲染与原文件导入一致。
5. 地区/海外账号域名前缀（首版以 cn 为主）。

### 已知实现取舍

- 地区/海外账号域名前缀为精简版，未知地区回退 cn；首版以 cn 账号实测。
- `qr` 字段已确认是内容 URL；若个别地区返回独立图片 URL，后续可改为直接加载图片。

### 真机联调进展（2026-12-02）

- Mac 基线：近 30 天 3 条游泳（225m/1542s/83·90kcal/均118·最高138/26点/9趟；1025m/3603s/654·701/139·160/60点/41趟；1000m/4389s/597·640/138·167/74点/40趟），均蛙泳。
- 真机现象：申请二维码成功（弹窗/二维码可达）；用户扫码批准后，**长轮询 `poll_qr_login` 返回 HTTP 403**。
- 已排除：Mac 同账号域 64ms 返回 200；未批准时长轮询在 Mac 无论带不带 `uLocale` Cookie、换何种 UA 均挂起 ReadTimeout，不返 403；UA 不是风控因素。
- 本轮加固（待装机重试）：
  - `MiHTTP` 增加内存 Cookie 桶，跨请求累积 `Set-Cookie`（对齐 Python `requests.Session`，把申请阶段的 `uLocale` 带到轮询）。
  - 非 2xx 错误把响应 Body 前 200 字符带进 `MiError.api`，用于区分 403 是风控页还是业务 JSON。
- 待定性：真机 403 属真机出口 IP/设备指纹风控，还是请求构造缺陷；需拿到 403 响应体与头再判断。设备 unavailable（锁屏/断开）前新版尚未装上真机。
- 二轮修复：
  - **二维码空白**：`UIImage(ciImage:)` 不自动渲染 CIImage，改用 `CIContext.createCGImage` 渲染成 `CGImage` 再建 `UIImage`；兜底文本在 `qr` 为空时回退显示 `loginUrl`，便于区分「没拿到数据」与「图渲染失败」。
  - **超时拆分**：申请二维码 20s 快速失败；长轮询 120s 悬挂等待（对齐 Python `_LONG_POLL_TIMEOUT_S`）；STS/续期 30s。
  - 轮询改为申请后立即后台悬挂（`pollTask`），对齐官方 SDK/Python `login_qr` 时序。
  - **二维码字段口径（关键修正）**：服务端 `qr` 字段只是二维码**图片地址**，不能再编码成码；真正要编码进二维码图案的是 **`loginUrl`**（`/longPolling/login?ticket=…`）。对齐上游 CLI `_show_qr`：`_render_qr(login_url, …)`，`qr` 仅作图片地址展示。此前误用 `qr` 编码，导致小米 App 提示「不是有效的二维码」。
- 三轮修复（STS 换令牌）：
  - **STS 查询参数丢失**：`MiHTTP.get` 用 `queryItems=` 整体替换，把 `location` 自带的 `d/ticket/auth/nonce/_ssign` 全部丢掉，服务器回 `200 ok` 但不种令牌 Cookie。改为在 `percentEncodedQuery` 末尾追加。
  - **`+` 被改写（决定性根因）**：`URLComponents.queryItems` 往返会把 base64 值中的 `+` 解码成空格再编码，STS `auth=+ySBY…` 发出时变成 `ys3BY…`，服务端严格校验后拒绝下发令牌。对比真机诊断中 `location` 与 `finalURL` 的 `auth` 头部直接定位。修复：参数不再走 `queryItems`，统一用 `addingPercentEncoding` 做完整百分号编码后拼接（与 Python `requests` 的 `params=` 行为一致）。
  - 对照验证：Mac 上 Python 扫码路径同样走 `ak` 数据中心、同一 `location` 形态，STS 成功下发 `serviceToken`（192 字符）；**一个 `location` 只能兑换一次**，重放必失败，因此真机必须首次成功。
- 四轮修复（拉取 401 → 续期误触发）：
  - 现象：拉取报「serviceLogin 结果缺少字段：ssecurity, nonce」。
  - 根因：`MiTransport.send` 同样用 `queryItems` 往返，`MiCrypto.encryptQueryParams` 输出的 base64 值（`data/rc4_hash__/signature`）中 `+` 丢失，签名校验失败返回 401；`MiTransport` 误判为令牌过期触发续期，续期响应的 `ssecurity/nonce` 又在 `Extension-Pragma` 头中未被取到。
  - 修复：`send` 改为对加密参数完整百分号编码后拼接，不再经过 `queryItems`。
  - **结论**：所有含 base64 的查询参数在 iOS 上都不能经 `URLComponents.queryItems` 往返，必须手工编码拼接。
- **✅ 真机端到端打通（2026-12-02 14:32）**：扫码登录成功 → STS 换到令牌 → 拉取近 30 天 3 条游泳（225m/1025m/1000m）→ 专项指标（Swolf/划频/训练负荷/恢复时间等）完整解析 → 用户核对基线确认无误 → 写入健康库。Mac 中转链路已可去掉。
- 遗留：首次点「连接小米账号」弹窗二维码偶发空白，取消后再点才出码；待加申请加载态与冷启动渲染加固。
- 五轮修复（首次弹窗空白）：
  - 时序改为**点击即弹窗**：`beginSignIn` 先置 `showSignIn=true` 并显示「正在向小米申请二维码…」进度，申请完成（`loginUrl` 就绪）后再渲染二维码；此前是先等网络申请（最长 20s）再弹窗，冷启动慢时表现为「点了没反应 / 弹窗空白」。
  - 申请按钮加加载态并 `.disabled`，防止重复点击触发并发申请；`MiBridge.beginSignIn` 先取消仍在悬挂的旧 `pollTask`，避免两个长轮询互相覆盖结果。
  - 弹窗「取消」改为调用 `cancelSignIn()`，真正终止后台长轮询，而非仅关闭视图。
  - 二维码渲染加固：`CIContext` 改为静态复用（冷启动每次新建时首帧 `createCGImage` 可能返回 nil），并加 `[String: Image]` 渲染缓存；「打开授权页面」「我已批准」在链接就绪前禁用。
- 六轮（自动同步，减少手工）：扫码弹窗改为 `SignInPhase` 状态机（`applying → waitingScan → syncing → 完成/failed`）。二维码就绪后立即在后台 `waitForApproval`，用户扫码批准后**自动**拉取当前日期窗口的记录并装入 `drafts`，随后关闭弹窗回到主界面；去掉了「我已批准，等待同步」按钮。`syncing` 阶段显示进度圈、禁止取消与下拉关闭；失败时在弹窗内显示原因并提供「重试同步」。
- 七轮（趟数写入）：此前趟数只写在自定义 metadata `x-laps`，健身 App 不展示自定义键。改为在 `HKWorkoutBuilder` 中按「总时长 ÷ 趟数」生成 **N 个等时长 `HKWorkoutEventTypeLap` 事件**，健身 App 据此显示分段/趟数，并按事件区间切分已有距离/划水样本作分段明细。HealthKit 没有「趟数」字段，也没有距离/划水的事件 metadata 键；逐趟真实时长待 record 逆向后可替换等时长切分。

