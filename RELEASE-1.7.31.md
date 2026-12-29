# 1.7.31
修改：右侧快捷条上下拖动按成熟方案重写——@GestureState 临时拖动量 + 已提交位置（offset=committed+gesture），拖动中 transaction 无动画 1:1 跟随；手势改全局坐标系（旧版默认本地坐标，面板被 offset 移动后原点跟着动、translation 反馈抖动）；minimumDistance 由 8 降到 2（旧版识别瞬间已约 8pt、起拖先跳一截），拖过 8pt 仍锁存取消点击防误触、轻点照常展开/启动；onChanged 不再每帧写多个 @State/取消定时器（旧版整面板含毛玻璃每帧重建），一次性处理只在起拖时做，玻璃层 compositingGroup 预合成、拖动只做 offset transform；越界改橡皮筋阻尼（旧版硬 clamp 到界突然粘住），松手用可打断 interactiveSpring 带 predictedEndTranslation 速度惯性滑行后吸附到合法范围；位置仍只在松手写一次持久化。其它流程未动。
解决：右侧快捷条上下拖动不顺滑——起拖跳变、跟手发涩抖动、到界粘住、松手生硬停。
