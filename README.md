<img src="TouchIcon.png" width="72" alt="">

# GlimmerCue 微光台

把螢幕下方的 iPad 或手機變成 Mac 的桌面控制台。快捷頁可開啟常用 App 和資料夾、跑專注計時，以及讓 Mac 在下載期間保持喚醒。自動模式會隨 Spotify 或 Apple Music 播放顯示歌詞，開啟 OBS 時加入錄影與音訊面板。閒置時，iPad 會顯示帶時鐘的深夜街景。

## 安裝

需要 macOS 14 或更新版本，支援 Apple Silicon 與 Intel Mac。

從 [GitHub Releases](https://github.com/tofu1201/GlimmerCue/releases/latest) 下載 `GlimmerCue-macOS.dmg`，開啟後將 GlimmerCue 拖進 Applications。首次啟動會顯示權限設定，可直接按鈕允許需要的功能；之後可從選單列的「權限設定…」重新開啟。

目前發行檔使用專案本機憑證簽署，尚未經 Apple 公證。若 macOS 阻擋開啟，請到「系統設定 → 隱私權與安全性」選擇「強制打開」。

更新時，從選單列選「檢查更新…」，再按「下載並更新」。App 會驗證下載檔及發行簽章、替換並重新啟動，保留設定與 iPad 配對。也可下載 ZIP 手動安裝。

自行編譯需先安裝 Xcode Command Line Tools（`xcode-select --install`）：

```sh
git clone https://github.com/tofu1201/GlimmerCue.git
cd GlimmerCue
./build.command
open "$HOME/Applications/GlimmerCue.app"
```

## 使用

1. 讓 Mac 和手機或平板連上同一個區域網路。在 Mac 選單列打開 GlimmerCue，選「iPad 控制板」並點「開始配對手機或平板」，接著任選一種方式：
   - **掃碼**：用相機掃描 QR Code。
   - **6 位數代碼**：在手機或平板的瀏覽器輸入 Mac 上顯示的網址，再輸入代碼。不需要接力或共用剪貼簿。代碼 5 分鐘後失效，輸錯 5 次也會作廢，可隨時換一組。
   - **AirDrop**：點「AirDrop 或分享…」把連結直接傳過去。

   若想全螢幕使用，可從 Safari 的分享選單選「加入主畫面」。主畫面 App 和 Safari 的配對資料分開，第一次開啟時再輸入一次代碼即可；之後要新代碼，從 Mac 選單列選「配對手機或平板…」。
2. 在 Mac 開啟 Spotify 或 Apple Music，於 GlimmerCue 選擇播放來源並按「連接播放進度」，允許控制該播放器。自動模式會跟隨正在播放的 App。iPad 歌詞頁的「設定」可切換來源和字級，也可跳到上一句、下一句或拖曳播放進度。歌詞會依序從 LRCLIB、網易雲音樂與 QQ 音樂搜尋，只有純文字的歌可手動翻詞。也可在 Mac 選「Lyricify 視窗」分享它的歌詞畫面。
3. 開啟 OBS 就會出現錄影面板。要查看即時電平，請啟用 OBS 的 WebSocket 伺服器，再到 GlimmerCue 的 OBS 設定連線。點面板的「顯示錄影檔」可在 Mac 的 Finder 找到錄影位置。使用 Discord 靜音與拒聽功能時，請依 Mac 的提示允許「輔助使用」。麥克風暫時讀不到時，可直接在 iPad 點「重新連接麥克風」；若 Discord 正顯示設定或對話框，請先關閉它。
4. 在 Mac 的「iPad 控制板 → 常用啟動項目」加入常用 App 或資料夾，也可以把它們存成「工作組合」。iPad 快捷頁的「日常、收藏、組合」會在同一個畫面內切換，項目多時左右滑或點箭頭換頁。點鉛筆後可選擇卡片、調整順序。要把快捷頁單獨加入 iPad 主畫面，先用 Mac 選單列的「複製快捷頁連結」在 Safari 開啟。
5. 在快捷頁點「專注計時」可開始 25 分鐘專注或 5 分鐘休息。點「保持喚醒」可讓 Mac 在接下來的 30、60 或 120 分鐘繼續工作，螢幕仍可依系統設定關閉。
6. 點月亮預覽夜景，點旁邊的箭頭設定閒置時間或靜態省電模式。輕點夜景即可回到控制台。
7. 選單列的「桌寵設定」可切換敲鍵盤貓、邦鼓貓、像素小貓，以及配色與大小。敲鍵盤與點滑鼠時會拍爪，連續輸入會顯示連擊；點貓可摸摸，拖曳可移動，按右鍵也能換玩法。鍵盤互動沿用輔助使用權限。
8. 快捷頁的「傳文字到 Mac」可把手機上的文字放進 Mac 剪貼簿，或直接在 Mac 開啟網址。也可以靜音 Mac，或用「關閉 Mac 螢幕」只關掉顯示器。控制板使用區域網路的 HTTP 連線，請勿用來傳送密碼。

iPhone 等小螢幕會使用專用的簡化版面：歌詞與按鈕較大，歌詞設定、夜景與全螢幕收在右上角的「⋯」。OBS 開啟時，「整合」頁只留歌詞與錄影控制，場景和音訊混音器在「OBS」頁。

## 測試

```sh
./Tests/pairing.command
```

不需要簽署憑證，也不會動到已安裝的 App。
