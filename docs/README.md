# candidatebar.koplugin

KOReader 拼音输入法增强插件。启用后，在输入框中显示已输入的拼音，并在键盘上方显示候选词栏。

本项目基于 [pinyinplus.koplugin](https://github.com/finlater/pinyinplus.koplugin) 重构。

## 功能

- 在输入区实时显示输入拼音。
- 在键盘上方显示候选词栏。
- 候选词按选择频率动态排序。
- 空格／回车上屏首候选。
- 无输入时 ▼ 收起键盘。

## 截图

<div style="display: flex; flex-direction: row; flex-wrap: wrap; gap: 10px; max-width: 1000px; justify-content: left;">
<img src="pic/1.png" width="240" height="324" alt="" style="object-fit: contain;" />
<img src="pic/2.png" width="240" height="324" alt="" style="object-fit: contain;" />
<img src="pic/3.png" width="240" height="324" alt="" style="object-fit: contain;" />
</div>

## 安装

1. 下载本仓库文件。
2. 将 `candidatebar.koplugin` 文件夹放入 KOReader\plugins 。

```text
目录结构示例：

koreader/
└── plugins/
    └── candidatebar.koplugin/
        ├── _meta.lua
        └── main.lua
```

## 使用

1. 打开 KOReader 的设置菜单。
2. 进入 设备 -> 键盘 -> 键盘布局设置 -> 简体中文（zh_CN）。
3. 勾选 `显示候选词` 启用本插件功能，勾选 `动态排序` 启用候选词按选择频率动态排序功能。
4. 取消勾选 `显示候选词` 则默认变为 KOReader 原生的无候选词状态，本插件功能禁用。
5. 候选词全部来自 KOReader 官方内置词库，插件不自带任何词库文件。

## 说明

- 本插件旨在轻量化改进 KOReader 的拼音输入体验，但目标不是提供一个大而全的拼音输入法。
- 多语言依赖 KOReader 原生翻译表支持，可结合 [1-gettext-translate.lua](https://github.com/GOSENGWONG/koreader.patches/blob/main/1-gettext-translate.lua) 用户补丁使用。
- 如需完整、全面的输入体验，建议使用 [pinyinime.koplugin](https://github.com/Merpyzf/pinyinime.koplugin)。
