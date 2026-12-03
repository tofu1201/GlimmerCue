<img src="TouchIcon.png" width="72" alt="">

# GlimmerCue 微光台

把螢幕下方的 iPad 變成 Mac 的桌面控制台。快捷頁可開啟常用 App 和資料夾、跑專注計時，以及讓 Mac 在下載期間保持喚醒。自動模式會隨 Spotify 或 Apple Music 播放顯示歌詞，開啟 OBS 時加入錄影與音訊面板。閒置時，iPad 會顯示帶時鐘的深夜街景。

## 安裝

需要 macOS 14 或更新版本，以及 Xcode Command Line Tools。首次安裝開發工具可執行 `xcode-select --install`。再用以下指令下載並安裝。

```sh
git clone https://github.com/tofu1201/GlimmerCue.git
cd GlimmerCue
./build.command
open "$HOME/Applications/GlimmerCue.app"
```

## 使用

1. 讓 Mac 和 iPad 連上同一個區域網路。在 Mac 選單列打開 GlimmerCue，進入「iPad 控制板」，點「顯示 iPad 配對碼」，用 iPad 掃碼。若想全螢幕使用，可從 Safari 的分享選單選「加入主畫面」。
2. 在 Mac 開啟 Spotify 或 Apple Music，於 GlimmerCue 選擇播放來源並按「連接播放進度」，允許控制該播放器。自動模式會跟隨正在播放的 App。iPad 歌詞頁的「設定」可切換來源和字級，也可跳到上一句、下一句或拖曳播放進度。歌詞會依序從 LRCLIB、網易雲音樂與 QQ 音樂搜尋，只有純文字的歌可手動翻詞。也可在 Mac 選「Lyricify 視窗」分享它的歌詞畫面。
3. 開啟 OBS 就會出現錄影面板。要查看即時電平，請啟用 OBS 的 WebSocket 伺服器，再到 GlimmerCue 的 OBS 設定連線。點面板的「顯示錄影檔」可在 Mac 的 Finder 找到錄影位置。使用 Discord 靜音與拒聽功能時，請依 Mac 的提示允許「輔助使用」。
4. 在 Mac 的「iPad 控制板 → 常用啟動項目」加入常用 App 或資料夾，也可以把它們存成「工作組合」。iPad 快捷頁的「日常、收藏、組合」會在同一個畫面內切換，項目多時左右滑或點箭頭換頁。點鉛筆後可選擇卡片、調整順序。要把快捷頁單獨加入 iPad 主畫面，先用 Mac 選單列的「複製 iPad 快捷頁連結」在 Safari 開啟。
5. 在快捷頁點「專注計時」可開始 25 分鐘專注或 5 分鐘休息。點「保持喚醒」可讓 Mac 在接下來的 30、60 或 120 分鐘繼續工作，螢幕仍可依系統設定關閉。
6. 點月亮預覽夜景，點旁邊的箭頭設定閒置時間或靜態省電模式。輕點夜景即可回到控制台。
