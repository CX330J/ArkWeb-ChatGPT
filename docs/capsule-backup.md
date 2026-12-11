# ArkWeb 通用设置与备份

在任一应用中打开胶囊，进入「控制中枢 → 多开账号 → 通用设置」。在「代理备份」一行点「导出」，用系统文件选择器保存 `.arkwebbackup` 文件。在 ChatGPT、Muse 或 Gemini 的同一行点「导入」，选中文件并确认，应用会重启并恢复代理配置。新备份直接导入，旧版加密备份使用导出时设置的密码解锁。

备份文件包含代理模式和端口、切网规则、节点筛选与选择、链式出口、订阅及其 YAML 配置。多开账号、登录会话、浏览指纹、界面偏好和应用专属设置留在各自应用里。导入旧版备份时也只恢复代理配置。导出的文件含可直接读取的代理凭据和订阅链接，请妥善保管。导入后的代理凭据存入目标应用的 HUKS 密钥库。

三个独立安装包共用同一备份格式，通过系统文件选择器交换文件。鸿蒙共享目录需要平台为这些包配置同一个应用组 ID。参见 [HarmonyOS Context.getGroupDir](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-ability-kit/js-apis-inner-application-context.md#contextgetgroupdir)。

## 维护三个项目

以 ArkWeb-ChatGPT 的胶囊备份、通用设置页和链式出口卡片为源。修改后，在三个仓库的共同目录运行以下命令，将这些文件同步到 ArkWeb-Muse 和 ArkWeb-Gemini。三个项目都保有自己的源码和本地首选项命名，可以独立构建。

    python ArkWeb-ChatGPT/tools/sync-capsule.py
    python ArkWeb-ChatGPT/tools/sync-capsule.py --check

备份格式按版本验证。增删存储字段时同步更新版本和读取逻辑，并验证旧备份能按预期恢复。
