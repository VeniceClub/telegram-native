# Telegram Native

Swift 与 SwiftUI 编写的 macOS 多账号 Telegram 客户端。随应用打包 Telegram 官方 TDLib 1.8.71。应用支持搭载 Apple 芯片的 Mac，系统要求 macOS 15 或更新版本。

## 开始使用

1. 解压并打开 Telegram Native，点击「添加账号」。应用能读取旧版 Relay Desk / Telegram Deck 的 Telegram 卡片名称。
2. 首次使用时，在「设置 Telegram API」中填入自己的 API ID 和 API Hash。打开 https://my.telegram.org/apps，在 API development tools 查看凭据。凭据和本机数据库加密密钥保存在 macOS 钥匙串。
3. 在每张账号卡片内单独扫码或用手机号登录。需要时输入验证码和两步验证密码。旧版网页的登录会话需要重新建立。
4. 点击左侧卡片切换账号，或用 ⌘1 至 ⌘9 切换前九个账号。聊天区支持会话列表、本地与公开会话搜索、归档和聊天分组、历史消息、文本收发、回复、编辑、转发、删除、表情回应、照片与文件发送、照片预览与附件打开。
5. 卡片分别显示「全部」和「归档」的未读消息数。「全部」对应主会话列表，归档消息计入自己的角标。Telegram 允许响铃时即播放提示音。响铃期间收到的多条提醒合并为一声，上一声播完后补播。左下角的「设置」可以关闭或试听提示音。

后台账号收到新消息且未静音未读数增加时，如果没有收到对应的 Telegram 通知，客户端会在约 4 秒后补响。启动时已有的未读数不触发补响。

## Zoom、Teams 和 Lark 网页版

点击左侧 Telegram 账号列表下方的 Lark、Teams 或 Zoom 卡片即可打开对应的官方网页。在网页内使用自己的账号登录。三个服务分别保留自己的网页登录资料，第一次打开时才载入该网页。上方工具栏提供网页导航、重新载入和在系统浏览器中打开的入口。组织的单点登录和会议权限由各服务决定。

网页登录并加载后，服务卡片会在网页报告数字时显示未读数。打开其他卡片不会主动卸载已加载的网页。网页只显示圆点、后台暂停更新或当前组织配置不提供数字时，卡片无法取得未读总数。

打开的网页在无操作满 60 秒后自动刷新。输入中的表单、未发送的草稿、登录流程、下载和有媒体活动的会议会推迟刷新。

网页主进程停止时，卡片会自动重新打开网页，继续使用该服务原有的登录资料。自动重试的等待时间依次为 1 秒、5 秒、15 秒。三次都失败后，可使用「重试」手动载入。

macOS「控制台」可按子系统 `com.telegramdeck.native` 和类别 `WorkWeb` 查看本地刷新、进程停止和恢复结果。日志只记录服务名称和事件时间等诊断信息。

## 输入与外观

打开 Telegram 聊天时会自动加载最近 24 小时的消息。没有近期消息的会话保留最近一条作为上下文。点「加载更早的聊天记录」可继续查看。

在群聊输入 `@` 或 `＠` 搜索群成员。可点击成员，或用方向键选择后按 Return。选中后再按 Return 发送，Escape 可以关闭建议列表。

- 在消息输入框按 ⌘V 粘贴图片，可预览后按 Return 或点「发送」。照片随聊天载入并自动显示缩略图，点击可查看原图。
- Return 或数字键盘 Enter 发送，Shift+Return 换行。中文输入法有候选词时，Return 先由输入法处理。
- 单勾表示已发送，双勾表示 Telegram 已同步已读。点击消息旁的「⋯」即可删除，确认框显示 Telegram 允许的删除范围。
- 在左下角「设置 → 外观」选择白天、黑夜或跟随系统。

应用运行时每小时释放已缓存的后台会话消息和照片预览，并请求系统回收可释放的分配器内存。当前聊天、草稿、登录会话和本机数据库会保留。休眠跨过清理时间时，唤醒后补做一次。左下角可点击「立即回收内存」。TDLib 仍保持连接以同步消息。

当前版本尚未提供语音或视频通话、秘密聊天、语音录制以及所有 Telegram 消息类型的完整交互。测试使用真实 TDLib 验证两个客户端的创建、状态回调和关闭，用测试消息验证多账号路由及内存回收。真实账号和实际网络收发仍需登录验证。此应用采用本地签名，未经过 Apple 公证，也与 Telegram 官方应用无隶属关系。

## 构建

安装 Apple Command Line Tools。在搭载 Apple 芯片的 Mac 上依次执行：

```sh
./prepare-runtime.sh
./build.sh
./test.sh "$PWD/Runtime/libtdjson.dylib"
```

运行库准备脚本下载并验证 Homebrew 的 TDLib 和 OpenSSL 构建包，将动态库路径调整为应用内路径。许可证放在应用的 Resources/Licenses 目录。

可在本机打包时传入 MP3 提示音。第三个参数是可选的私人 Telegram 配置文件路径，留空时可在应用设置中配置。私用音频和凭据保存在源码仓库之外。

```sh
./build.sh ./build ./Runtime "" /path/to/local-notification.mp3
```

## 导入 GitLab

解压源码，将包含 `README.md` 和 `.gitignore` 的目录作为仓库根目录。该目录包括 Swift 源码、macOS 设置、构建脚本和测试。开发者可以通过应用设置自行配置 Telegram API。源码仓库应使用空的 GitLab 项目，运行库由构建前的准备脚本生成。

```sh
git init -b main
git add .
git commit -m "Import Telegram Native 1.12"
git remote add origin 'git@gitlab.com:YOUR_GROUP/telegram-native.git'
git push -u origin main
```
