# ARMUX-Safe-1.8.3 Dictation & Eye Capture

当前版本为 `1.8.3`（Build `10803900`）。测试或升级时请同时使用同一版本的 Mac 和手机端；旧版语音桥不认识新增听写命令。

## 使用

1. 用触控板点选 Mac 上的输入框，按住手机黑屏页的「按住说话」。头显提示豆包 Fn 或手机听写后再说话。松手结束，ARMux 不会补回车。
2. 头显键盘分区占约 35% 高度，另 65% 显示桌面。键盘可换到上方，收起还原。iOS 在键盘开启期间缩小完整桌面并暂停缩放，鼠标在键盘上移动时冻结 Mac 指针。Android 按点击位置安排桌面区域。
3. 把带 Eye 的头显接在手机上并连接 Mac。发现有线通道后显示拍摄入口，首次取景成功才能确认 Eye 可用。未连接时不调用手机摄像头。普通投屏不发相机启动指令。
4. 「拍照」短暂接收实景，预热后取一帧 JPEG，随即停止。这里只处理 ARMux 发起的新拍摄。眼镜实体快门、旧照片导出和传感器原生高分辨率拍摄不在此流程中。
5. 点击「虚实录屏」开始，第二次点击结束，手机保存 H.264 MP4。首版无声，避免把旁人交谈和听写录入。预设实景为底，Mac 画面宽度上限约 60%，居中偏上。iOS 长按录屏键还可选 70% 的半透明预设。窗口固定在画面坐标中，未做空间锚定或遮挡估算。头显里的状态提示、手机按钮不会出现在录制文件里。

## 平台边界

- Mac 识别已配置并运行的 DoubaoIme。按键需配置为按住 Fn，桥接进程需具备辅助功能和发送按键的权限，焦点必须是可编辑、非密码的控件。Fn 回执表示已发送修饰键事件，输入法没有向 ARMux 提供识别成功的回执。部分应用不公开可编辑焦点或不支持 AXSelectedText 写入，这时应保留草稿或改用头显键盘。不会主动启动豆包聊天或切换系统输入源。
- iOS 手机回退仅使用支持设备端识别的系统语音服务。首次授权后重新按住。合录优先使用 [视频渲染器当前帧](https://developer.apple.com/documentation/avfoundation/avsamplebuffervideorenderer/displayedpixelbuffer%28%29)，硬件投屏需要 iOS 17.4 或更新版本。旧系统仍可用 VNC 有效帧合录。相册只请求添加权限。
- Android 使用 [系统语音识别服务](https://developer.android.com/reference/android/speech/SpeechRecognizer)，优先使用设备端识别，其他系统实现可能使用网络。Android 10 起通过 MediaStore 写入。较早版本在首次拍摄前申请写入权限。合录依赖有效的桌面帧。
- 两端都需要外接显示和有线网络在同一手机上可用。Mac 上的接收测试不能代替手机端的有线网络路由、权限、相册、后台切换、持续耗电和温升测试。

## 接口和中断

PHV1 的 CMD_KEY 与 META 复用已认证的连接。每次按住生成 8 位十六进制标识。三个平台都不把听写正文写到会话状态文件。

| 手机发送 | Mac 处理 |
| --- | --- |
| `DICT_BEGIN:<id>` | 回 `DICT:<id>:FN`、`PHONE` 或 `BLOCKED`。仅 FN 允许临时上行，独立于 AI 唤醒和静音开关。 |
| `DICT_KEEP:<id>` | 约每秒续期，重新核对输入焦点。断续 3 秒或超过 65 秒停止，回 `STOPPED`。 |
| `DICT_SIZE:<id>:<UTF-8 总字节数>` | 多包时先声明长度，最多 32768 字节。避免只插入第一包就回执。 |
| `DICT_TEXT:<id>:<文字>` | 每包含前缀至多 1024 字节，按 Unicode 码点切分。收齐、重新核对焦点、一次插入后回 `INSERTED`。失败回 `BLOCKED`，不自动重发。 |
| `DICT_DRAFT:<id>` | iOS 明确选择重试草稿时重新绑定当前焦点，不触发 Fn。 |
| `DICT_END:<id>` | 只释放当前连接的匹配按压，清空未完成的内容。断开、接管、锁屏也会释放。 |
| `WAKE_OPTION` | 仅唤醒 Skydive。未发现时回 `SKYDIVE_STATE:MISSING`。 |

实测 XREAL 1 Pro+ 的 USB 标识为 3318:0444，1080p 镜像时在 Mac 上可同时从两条有线链路取得 1280×720 HEVC。按 [XREAL 1S 接收记录](https://zenn.dev/ryugo/articles/xreal-eye-ios?locale=en) 和 [Eye 协议记录](https://github.com/nikryden/Screen-XREAL-1S/blob/main/docs/findings/xreal-eye-camera.md) 核对后，在 1 Pro+ 上验证了先连视频 52995 再连控制 52999，启动 0x2781，视频 0x2785，6 字节包头加 97 字节元数据，停止 0x2782。忽略 0x278A 遥测消息，停止确认不要求事务号原样返回。测试原片、示例视频和用户设备标识均不入仓。

## 验收

- `bash scripts/check-eye-input.sh` 检查按键、超时、换焦点、长句、音频路由、分包、合成、JPEG 和无声 MP4。可用 iPhoneOS SDK 时再执行完整 Swift 类型检查。
- `python3 scripts/run_apple_behavioral_checks.py .` 检查键盘点按、双通道锁屏、断开与解锁后首帧。
- `CI=true python3 -m unittest discover -s tests -v` 运行完整仓库回归。另行执行原生 C、Swift 的优化构建和两个程序的 `--self-test`。
- 安装候选包后的手机实测应覆盖有无豆包、双端均不可用、已静音时按住松开、换窗口、遮挡敏感信息、拒绝相册权限、断开头显、切后台、录制中锁屏。确认相册每次只有一份成品，录屏里有真实环境和实时变化的电脑内容，且没有手机控件、锁屏内容或意外音轨。长时间合录时实测帧率、音画延迟、功耗与温度。
