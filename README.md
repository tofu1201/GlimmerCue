<img src="TouchIcon.png" width="72" alt="">

# GlimmerCue 微光台

把螢幕下方的 iPad 變成 Mac 的歌詞與錄影控制台。播放 Spotify 時顯示同步歌詞，暫停時切回自訂快捷鍵。開啟 OBS 後，同一頁就能切換場景、控制錄影和查看音訊電平。閒置時，iPad 會顯示帶時鐘的深夜街景。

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
2. 在 Mac 開啟 Spotify，於 GlimmerCue 點「連接 Spotify 播放進度」。在 iPad 可調整歌詞字級、跳到上一句或下一句，也能拖曳歌曲進度。同步文字取自 LRCLIB，只有純文字的歌可手動翻詞。若歌詞只在 Lyricify 找得到，可在 Mac 改選「Lyricify 視窗」並開啟分享。
3. 開啟 OBS 就會出現錄影面板。要查看即時電平，請啟用 OBS 的 WebSocket 伺服器，再到 GlimmerCue 的 OBS 設定連線。點面板的「顯示錄影檔」可在 Mac 的 Finder 找到錄影位置。使用 Discord 靜音與拒聽功能時，請依 Mac 的提示允許「輔助使用」。
4. 在「快捷 → 調整順序」排列常用按鈕。點月亮預覽夜景，點旁邊的箭頭設定閒置時間或靜態省電模式。輕點夜景即可回到控制台。
