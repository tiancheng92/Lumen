# Lumen 场景引擎

`SceneRenderer`、`VideoRenderer`、`WebRenderer` 和 `assets` 来自 [MirageWallpaper v1.1.7](https://github.com/laobamac/MirageWallpaper/tree/443e1dc9a270cac758938cdcb2a1e4c6df009068)（© 2026 王孝慈）。Lumen 在仓库内直接维护修改后的源码和资源。见 [GPL-3.0](LICENSE) 及各组件的版权和许可文件。`vulkan` 中的 MoltenVK 1.4.2 沿用其 [Apache-2.0 许可](vulkan/LICENSE)。

## 渲染路径

- Rust 负责资源打包、包内索引与共享映射、纹理布局校验、显示节拍和原生 Metal 绘制。场景解析、脚本、骨骼动画以及 SPIR-V 转译仍使用原引擎和 SPIRV-Cross。macOS 宿主负责窗口、显示器和输入。
- 统一内存设备优先使用原生 Metal。每个显示器保留自己的绘制尺寸和时钟。同一 GPU 可复用已上传的只读纹理，字形图集单独更新。静态纹理在共享前完成 [Metal 无损布局优化](https://developer.apple.com/documentation/metal/optimizing-texture-data)，准备绘制前释放临时上传队列。Rust 持有材质参数缓冲，上一帧执行完成后，场景直接写入下一帧的骨骼、频谱和材质参数。
- 着色器编译器只对采样条件确定的单级纹理尝试零遮罩优化。检测到导数、流程控制或不支持的操作时保留原路径。优化后的着色器使用独立的缓存键。
- `OptimizeWater` 核对着色器源码后，跳过水面遮罩外的采样和已消失的雨滴涟漪。原生 Metal 仅对已验证的单采样潮汐着色器提前判断遮罩，并保留距离计算的浮点舍入。更新转译器后应复查原始像素和多重采样耗时。
- QuickJS 复用内置 Vec3 的字段布局。数字构造仍检查原型链和脚本中断。子类、原型赋值器和自定义字段按脚本语义处理。改动 Vec3 的构造或字段顺序时，同时检查 `JS_SetNumericTripleConstructor`、`JS_ReadNumericTriple` 和 `ScriptCompatibilityRegression`。
- QuickJS 在普通三参数调用处识别仅做数值运算并调用内置数学函数的短函数。三个参数都是数字且函数属于当前执行环境时，可以省去新建解释器栈帧。每次调用都重新读取方法和闭包变量。遇到访问器、代理、类型转换或即将触发脚本中断时，交给常规解释器执行。
- 渲染目标每次都清除时，Apple GPU 可把多重采样或深度数据留在片上。任何一次绘制需要载入旧值，就保留对应缓冲。规则见 [Metal 的加载和存储操作](https://developer.apple.com/documentation/metal/setting-load-and-store-actions/)。
- 同一场景更新调色等属性时，下一次绘制准备可以复用静态纹理。切换作品时清空，视频与动态字形单独处理。调色着色器随构建编译，保留网格的纵坐标。末尾的全尺寸拷贝只有在源纹理已清空且没有其他读写时才可省略。
- [Rust 帧调度](rust/src/frame.rs)按显示器时钟选择最接近目标时间的刷新周期。比如 120 Hz 屏幕限制为 45 FPS 时，相邻两帧间隔 2 或 3 个刷新周期。暂停或长时间阻塞后丢弃积压的时钟事件。在 120 Hz 屏幕的 60 和 120 FPS 档，原生 Metal 直出会使用显示时钟给出的目标上屏时间，其他档位和快照保持立即提交。脚本场景默认以 60 Hz 采集鼠标输入，显示时钟能满足输入频率时共用一个时钟。
- 对于不支持的设备、视频纹理或材质，引擎使用随包编译的 Vulkan 和 MoltenVK。屏幕快照和离线烘焙从渲染目标读回像素。快照编码直接使用读回后保存的那份数据。

## 构建与验证

从 Lumen 根目录运行 `./build.sh test` 做回归，运行 `./build.sh` 构建、签名并安装。缓存位于 `~/Library/Caches/Lumen/build`。图形、字体和媒体依赖的版本及文件校验值在 [vulkan.sh](vulkan.sh) 和 [media.sh](media.sh)。构建过程无需 Mirage 发行包。

单独检查原生后端时，可运行 `MTL_DEBUG_LAYER=1 cargo test --locked --manifest-path scene/rust/Cargo.toml`。硬件测试需要可用的统一内存 GPU。对比画面时对同一烘焙请求固定随机种子和帧时刻，使用 `LUMEN_SCENE_TEST_VULKAN=1` 获取兼容路径结果。使用 `LUMEN_SCENE_TRACE=1` 检查原生路径是否接受场景。调色方向由 `WallpaperPositionRenderRegression` 独立检查，调整亮度后画面上沿仍应为红色，下沿仍应为蓝色。Apple 芯片上默认先测兼容路径，再禁用 Vulkan 驱动测试原生路径，避免自动回退掩盖回归。

[MeasuredMetalLayer](SceneRenderer/Tests/MeasuredMetalLayer.h) 只用于测试。编译 `MacDesktopHost.mm` 时定义 `LUMEN_SCENE_MEASURE`，运行时将同名环境变量指向一个尚不存在的临时文件。每行记录实际呈现时间、回调时间、宽高、设备已分配字节数、显示时钟的目标时间、进入绘制调度的时间、请求和取得 drawable 的时间。按屏幕和稳定播放区间分别统计 `presentedTime` 的相邻差值，单列未呈现帧。功耗对照保持分辨率、帧率、预载、调色和抗锯齿一致，分开统计进程能耗和整机功率。
