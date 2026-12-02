# 第三方许可

全部第三方许可与来源声明集中在仓库根目录 `LICENSES/`，iOS 与 Windows 共用：

| 文件 | 内容 |
| --- | --- |
| `NOTICE.md` | 按上游项目列出来源、固定提交、版权方、许可及改编部分 |
| `Apache-2.0.txt` | iWebPlus / iWebPlayer、LX Music Desktop |
| `GPL-2.0-only.txt` | FreeType GPL-2.0-or-later 许可选项的共享正文，文件名不限制其 “or later” 授权；Windows MpvKernel 实际选择 FTL |
| `GPL-3.0-only.txt` | 本应用、MeowMusic、QQMusicApi 与启用 GPL 的 iOS 视频 FFmpeg |
| `LGPL-2.1-only.txt`、`LGPL-3.0-only.txt`、`FFmpeg-LICENSE.md`、`FFmpeg-IJG-NOTICE.txt` | FFmpeg 上游许可正文与来源声明，实际构建许可见 NOTICE |
| `AetherEngine-EXCEPTION.txt`、`Aether-THIRD-PARTY-NOTICES.txt`、`WTFPL-2.0.txt`、`Aether-libzvbi-ure-MIT.txt`、`dav1d-BSD-2-Clause.txt` | iOS 可选 AetherEngine；dav1d BSD-2-Clause 正文也供 Windows MpvKernel 共用 |
| `NAudio-MIT.txt`、`FFmpeg.AutoGen-MIT.txt`、`FFmpeg-audio-NOTICES.txt` | Windows 音频托管包及两端独立 FFmpeg 9.0.1 音频闭包的附加声明 |
| `GCC-Runtime-Library-Exception-3.1.txt`、`MinGW-w64-runtime-NOTICE.txt`、`winpthreads-LICENSE.txt` | Windows 音频 GCC 支持库与音频／影片 MinGW、winpthreads 工具链运行库条款，GCC 的 GPL3 正文复用既有文件 |
| `MpvKernel-THIRD-PARTY-NOTICES.txt`、`libxml2-MIT.txt` | Windows libmpv 电影依赖、glslang 附加条款、LLVM 运行库例外与 libxml2 声明，复用共享 GNU／Apache 正文 |
| `bzip2-LICENSE.txt` | Windows MpvKernel 锁定 bzip2 1.0.8 的完整上游许可 |
| `api-enhanced-MIT.txt` | NeteaseCloudMusicApiEnhanced/api-enhanced |
| `KuGouMusicApi-MIT.txt` | MakcRe/KuGouMusicApi |
| `iwebplus-NOTICE.txt`、`meowmusic-NOTICE.txt` | 上游 NOTICE 原文 |
| `node-LICENSE.txt` | Windows 随应用发布的 Node.js |
| `nodejs-mobile-LICENSE.txt` | 仅 iOS 内嵌的 Node Mobile 18.20.4 及其第三方声明 |
| `qr-code-generator-LICENSE.txt` | QR Code generator |
| `quickjs-emscripten-LICENSE.txt` | 旧平台接入保留的 QuickJS／quickjs-emscripten MIT／版权声明，不进入当前 Windows 运行器 |
| `quickjs-ng-LICENSE.txt`、`openssl-LICENSE.txt`、`zlib-LICENSE.txt` | 通用运行器原生引擎及算法依赖，按 `scripts/script-host-native.json` 固定 |
| `Unicode-3.0.txt` | 原生引擎 Unicode 表与 runtime-bridge NFKC 数据（UCD 17.0.0）共用的完整 Unicode License V3／版权声明；原生表头提取并独立锁定 |
| `catpawrunner-MIT.txt` | Cat 兼容实现所参考 catpawrunner 的 MIT 正文 |
| `npm-node-compat-MIT.txt` | `@meowfilm/script-host` Node 兼容依赖闭包的 MIT 条款、缺失原始文件时的版权补充与 node-rsa 捆绑代码通知 |
| `npm-node-compat-BSD-3-Clause.txt`、`npm-node-compat-ISC.txt` | 对应 Node 兼容传递依赖的原始许可文本及缺失文件的版权补充 |
| `WebView2-LICENSE.txt`、`WebView2-NOTICE.txt` | Windows 书源交互使用的 Microsoft.Web.WebView2 1.0.4314.35 SDK 原始许可与第三方声明，不包括浏览器 Runtime 分发 |

每种许可正文只保留一份。代码与上游的对应关系记录在 `NOTICE.md`，不在代码目录中另放许可文件。

## 打包

`scripts/windows/build.ps1` 调用 `scripts/windows/package-licenses.mjs`，按固定清单把 Windows 使用的文件逐字节复制到 `build/windows/licenses`，并写入 `licenses-manifest.json`（源路径、输出路径、字节数、SHA-256）；`build-result.json` 记录该清单的哈希。`scripts/windows/package-runtime.mjs` 将 Node 及其许可分别放在 `runtime/node.exe`、`runtime/node-LICENSE.txt`，核对锁定哈希并在打包完成前写入 runtime manifest。仅 iOS 使用的 Node Mobile 许可由 Xcode 资源阶段随 App 携带，不加入 Windows 清单；其哈希由 `scripts/ios/ios-node-mobile.json` 固定并在准备构建输入时校验。

影视搜索的纯计算程序改编来源记录在 `NOTICE.md`，随运行器业务闭包打包，不携带参考服务器程序。共同音乐平台的 Node 改编路径同样归入 `NOTICE.md`；公共打包器携带现有 `NOTICE.md`、Apache-2.0、GPL-3.0、api-enhanced／KuGou MIT 正文及 iWebPlus／MeowMusic 原始 NOTICE，两端 wrapper 复用该清单产物。iOS 工程资源继续携带项目许可，Windows App 中央清单继续逐字节复制原有必要正文；不新建重复许可文件。来源声明不等于对没有独立许可声明的参考树另授分发许可。

runtime-bridge／script-host 及其运行依赖的原始声明由公共打包器保留；iOS runtime 另携带 `npm-node-compat-MIT.txt` 与 `npm-node-compat-ISC.txt`，Windows App 中央许可按固定清单复制同一兼容声明。当前 Windows 使用受信原生 QuickJS-NG／OpenSSL／zlib 与 source SDK，来源、补丁、构建输入、ABI／架构、产物和中央许可哈希按 `scripts/script-host-native.json` 复核；不复制旧 QuickJS WASM/asm.js。普通 npm 依赖按根 lock 解析并保留各包许可，中央归属及 catpawrunner 改编范围见 `NOTICE.md`。

公共来源运行时的 npm 依赖 `acorn@8.19.0`、`fontoxpath@3.34.0`、`linkedom@0.18.14`、`iconv-lite@0.6.3` 及其锁定的传递依赖随 runtime 闭包打包；打包器保留每个包的 `package.json` 与原始许可文件。完整包名、版本和许可类型见 `NOTICE.md`，实际发布闭包以 `runtime-manifest.json` 为准。

.NET、音频与影片静态／共享依赖及其他传递组件的发行义务需单独核对。清单中的 `redistributionPermissionVerified` 始终为 false，文件哈希或许可清单不等于分发授权。

新增或删除 Windows 使用的许可文件时，同步修改 `package-licenses.mjs` 的清单；仅 iOS 使用的许可同步工程资源与 iOS 构建输入策略。

## 文件安全

只读取固定清单中的本仓库文件，不递归发现。拒绝不安全/相对/UNC/设备路径、链接/重解析/硬链接、空/过大来源、缺失文件及目录冒充文件。每次检查文件身份、读取前后内容和长度；输出是构建暂存中新建的目录，最终随整个构建覆盖安装。

源根与显式 outputRoot 各自有边界，输出不能跳出 outputRoot。输出目录与文件独占创建并重新核对完整 inventory/hash。错误使用固定 code。

脚本宿主与影视规则共用 QuickJS-NG 0.18.0 派生源码、Unicode 表和平台载体，统一由 `scripts/script-host-native.json` 锁定。iOS 通过 `MeowScriptHost.framework` 承载，并由 Xcode 资源阶段携带 `quickjs-ng-LICENSE.txt` 和 `Unicode-3.0.txt`；运行器准备及打包核验源码、补丁、许可和 Unicode 表头声明，不放宽脚本载荷的 native/WASM 策略。
