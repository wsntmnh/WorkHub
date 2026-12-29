# 1.7.39
修改：扫描界面删除提示文字「对准车架号条码/二维码/VIN文字，点画面可对焦」，不再显示。上汽（VWMSContentView.swift）与鸿讯（HongXunContentView.swift）两处 hintLabel 默认提示均移除，hintLabel 默认隐藏（isHidden = true）；相机权限未打开、相机打开失败的错误提示保留，触发时设置文字并显示（isHidden = false）。不改其它流程。
解决：扫描界面底部提示文字遮挡/多余，界面更干净；出错时仍能看到原因提示。真机待 Ws 测试确认。
