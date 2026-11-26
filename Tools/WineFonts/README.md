# Wine 中文回退字体

随包的 `SourceHanSansCN-Regular.otf` 是 Adobe Source Han Sans 2.005R 发布的简体中文区域静态字体，内部族名为 `Source Han Sans CN`。原始文件按 SIL Open Font License 1.1 与上游许可证一并分发。[Adobe 的发行记录](https://github.com/adobe-fonts/source-han-sans/releases/tag/2.005R)

这个版本包含 U+2022、U+25E6、U+25A0 和 U+25CF 等常用遮罩符号，以及简体中文界面所需的字形。可从固定的上游提交重新取得原始文件。

```sh
./Tools/WineFonts/fetch_source_han_sans.sh
```

## WineForge 的 DirectWrite 掩码回退

WineForge 0.6.0.9 的补丁为 U+2022、U+25A0、U+25CF 和 U+25E6 添加思源黑体回退。当控件指定的字体含有所需字形时，仍优先使用该字体。构建脚本核对原版 PE 和 Unix 模块的 SHA-256，再核对补丁 PE 的导出和导入。探针在临时 prefix 对比原版与补丁的 `MapCharacters` 结果。

```sh
./Tools/WineFonts/build_wineforge_password_mask.sh
python3 Tools/WineFonts/test_wineforge_password_mask.py
```
