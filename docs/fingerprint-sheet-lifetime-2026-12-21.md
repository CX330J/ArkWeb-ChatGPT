# 指纹弹窗生命周期任务清单（2026-12-21）

- [x] 核对 main 与当前源码；仅保留原有 AGENTS.md 差异及本地签名保护。
- [x] 直接以本仓原始宿主运行 Muse 真实组件回归：22项中4通过、18失败，无取消或跳过；日志 `.local-build/fingerprint-lifetime-red-20261221.log`。
- [x] 同步已验证的宿主生命周期和账号代次检查。保存/随机换机仍完成原目标持久化，旧成功或失败不关闭新弹窗。
- [x] 本仓生命周期22/22通过；账号操作菜单、设置安全一致性、可迁移账号仓储3套回归全部exit=0。日志 `.local-build/fingerprint-test-*.log`。
- [x] 完整 debug HAP 编译、打包、签名通过，32s810ms。日志 `.local-build/fingerprint-lifetime-build-20261221.log`。

交付使用本单元三个明确文件，提交并推送 origin/main 后核对远端完整 SHA；实际核验结果写 `.local-build/fingerprint-lifetime-remote-20261221.json`，同时更新 Muse 中央任务清单。

本次 HAP SHA256：`2518A437C4705DAA4D1E035FA988806FA611CA8ECAAA208E9E25B13500A0112C`。

当前没有在线设备，未执行实际弹窗重建、逐帧或压力验收。
