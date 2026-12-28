# 面向仓库使用者的单 JNI `.so` 构建说明

本包的目标是 **每个 ARM ABI 只在 APK 中放一个含 JNI、mpv、FongMi FFmpeg 和 C++ runtime 的 `libfongmi_player.so`**；Android 的系统库仍是正常系统依赖。它不是静态 Android 可执行文件。

## 在 fork 里上传文件

先解压替换包。将解压得到的 `.github`、`app`、`buildscripts` 里的文件逐个放到 `IDCardWeb/mpv-android` 仓库的同名路径。**不要上传 ZIP 本身，也不要在仓库里新建一层 `github-static-files`。** 为避免工作流被提前发现，建议最后提交 `.github/workflows/static-player.yml`。

请完整上传这些文件：

1. `.github/workflows/static-player.yml`
2. `buildscripts/include/ci.sh`（完整替换）
3. `buildscripts/include/link-static-player.sh`（新增）
4. `buildscripts/include/static-player.py`（新增）
5. `buildscripts/scripts/ffmpeg.sh`（完整替换）
6. `buildscripts/scripts/mpv.sh`（完整替换）
7. `buildscripts/static-player/MPVLib.kt`（新参考模板，ci 会用它核对 JNI 声明）
8. `app/src/main/jni/audio_pcm.cpp`（完整替换；静态构建不再依赖 `dlsym` 找 mpv 符号）

例如：本目录的 `buildscripts/scripts/mpv.sh` 要替换 fork 根目录的 `buildscripts/scripts/mpv.sh`。使用仓库网页编辑时，先进入对应文件，粘贴完整内容并 Commit；新增文件通过 **Add file → Create new file** 建同一完整路径，随后粘贴并 Commit。GitHub 网页默认可能隐藏 `.github`，直接创建完整路径即可。GitHub 网页一次编辑一份文件，多份内容不能全部粘到一个文件里。

保留 fork 的动态 workflow 和原 `Android.mk`、`Application.mk`。本静态 workflow **不**执行 `ci.sh build` 的常规 Android app/`ndk-build` 路径，也不更改项目全局 Kotlin；输出中包含一份仅为单库加载修改的 `MPVLib.kt`。真实部署到播放器时，应将它与双 ABI `.so` 一起集成，使 APK `jniLibs` 内使用相符版本；若应用只合入 `.so` 而继续调用 `loadLibrary("mpv")`、`loadLibrary("player")`，JNI 不会正常启动。

## GitHub Actions 一键构建

1. 打开 `https://github.com/IDCardWeb/mpv-android`，切到以上文件已 Commit 的目标分支（fork 默认分支是 `fongmi`；不要切回上游的动态 workflow）。
2. 点击 **Actions**，如 GitHub 提示，先按 **I understand my workflows, go ahead and enable them**。
3. 左侧选 **Build FongMi single JNI library**。
4. 点 **Run workflow**，选择刚才 Commit 的分支，再按绿色 **Run workflow**。
5. 等待任务结束。失败时点开红色 step 查看日志；成功时进入该次 run 页面底部 **Artifacts**，下载 `fongmi-single-jni-arm`。
6. ZIP 中应包含 `jniLibs/armeabi-v7a/libfongmi_player.so`、`jniLibs/arm64-v8a/libfongmi_player.so`、`app/src/main/java/is/xyz/mpv/MPVLib.kt`、ABI ELF 验证报告与 `SHA256SUMS`。把两种 ABI 的 `.so` 放到宿主模块 `src/main/jniLibs` 的对应目录，并用产物中的 `MPVLib.kt` 替换**宿主里的 FongMi Kotlin 桥**，不要动 Java 委托器或 OSD/CA 资源。移除宿主模块里专门为旧 FongMi 方案拷入的动态库副本；**不要删宿主其他播放器自带的 FFmpeg 或 C++ 共享库**。

workflow 静态检查和 shell/Python 语法检查已通过；链接器脚本的 archive 闭包、ARM ABI、JNI 导出、DT_NEEDED、系统符号与 16 KiB 对齐检查有本地测试夹具回归。但这里没有执行完整 NDK 交叉编译，**Actions 真实产物生成及每 ABI 仅一个 JNI ELF 仍须在实际 run 日志和 Artifact 中确认**。如果本次已经有成功 run，应先解压刚下载的 ZIP 看文件名及 `SHA256SUMS`；ZIP 如仍只有 linker map，不要用于播放器，上传替换包中的新文件并重新 Run workflow。

产物的 ELF 检查只证明静态链接结构和 JNI 导出，不代表目标应用的所有 JNI 回调、Dolby Vision、解码器、Harmony 播放、渲染和 native ABI 兼容已经过设备验收。首次成功后还需要与对应 `MPVLib.kt` 集成，在播放器进程中测 ARMv7/ARM64 加载、启动、网络片、截图、音频 PCM、END_FILE 回调和释放后重建。
