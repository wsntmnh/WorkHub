# 1.7.34
根因（检查 1.7.33 代码）：折叠动画不是 transform-only。① 每个软件层都挂了随 foldPhase 动画的 brightness+saturation 颜色滤镜，含 WKWebView 的全屏层每帧都要做滤镜离屏渲染；② 折叠遮罩把 foldPhase 写进渐变颜色透明度，渐变色标不可插值，起始帧就跳到全暗（视觉顿挫），且与滤镜叠加；③ 切换用 DispatchQueue.main.async 同一轮 runloop 就开动画，新模块首次挂载（WKWebView 建层/首帧栅格）与动画抢同一帧，起步掉帧；④ 角度 78°+透视 0.45 形变过猛、采样面积大；⑤ 各模块内部毛玻璃/阴影随整层折叠参与合成，未预合成。
修改：去掉整层 brightness/saturation 滤镜，变暗只靠遮罩；遮罩渐变改静态固定色标（只栅格化一次），动画只改遮罩 opacity；每个软件层加 compositingGroup 预合成一张再做 rotation3D/scale/offset 变换，动画全程 transform-only，网页层不逐帧重绘；启动前用 CADisplayLink 等两帧，让起始折叠位与新模块首帧先提交栅格再动；角度 78°→70°、透视 0.45→0.38、时长 0.65→0.52 秒。折叠方向/铰链/深色衬底/防重复切换/模块常驻登录态不变，主页放大进入、右滑回主页、快捷条拖动未动。
解决：Foldy 折叠切换不流畅（滤镜离屏+遮罩跳变+首帧抢帧造成的顿挫掉帧），目标 60fps 平滑开合；真机流畅度待 Ws 测试确认。
