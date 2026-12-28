# readingCache 空結果汚染の監査と最小修正（2026-12-28、正確さ担当）

目的: acc26「readingEngine明示plamo設定時は救済経路が無く空結果がreadingCacheに残る」の確定。
対象は `Sources/GTAOverlay/main.swift` の `ReadingTranslationCache`（`readingCache`）のみ。
辞書・few-shot・SubtitleChangeDetector.swift・CaptureSource.swift・DisplayCoordinator.swift・
DiagnosticLogger.swiftには触れていない。

## (1) 空結果の書き込み・保持・再翻訳阻止の経路（file:line、修正後の行番号）

### 書き込み（store）
- `main.swift:5840` `translateReadingBlock` 末尾。`Task.isCancelled` でなければ常に
  `result` を trim して空なら `""` を無条件で `store`。エンジン（plamo/gemma/bookGemma）を
  問わず、失敗は必ずキャッシュされる（意図的設計、コメント5838「failures included」）。
- `main.swift:5710` `translateUILabel`（Gemmaラベル経路）。Gemmaが使えた値のみ store、空は
  書かない（空書き込みはここでは起きない）。

### 保持期間
- `main.swift:7885` `static let failureLifetime: TimeInterval = 600`（10分）。
- `main.swift:7984` `usable(_:)`: `!entry.translation.isEmpty || now - storedAt < 600s`。
  空翻訳のエントリは保存から600秒だけ「有効」として返り、それ以降は
  `value(for:)`（`main.swift:7965` 付近）がそのキーに対して `nil` を返す ——
  つまり10分経過で自動的に再翻訳の対象に戻る。`SubtitleTranslationCache.lifetime`
  （`main.swift` 内、900秒）と同じ「失敗もTTLで自然失効する」設計。

### 次回同一ブロックで再翻訳を阻む条件
- `main.swift:5759-5760` `translateReadingBlock` 冒頭のキャッシュ参照:
  `shouldUseCachedReadingBlock(retryFailed:, cachedIsEmpty:)`（`main.swift:5742-5743`、
  `!(retryFailed && cachedIsEmpty)`）。`cachedIsEmpty == true` かつ `retryFailed == false`
  のときだけ、ネットワークを一切呼ばずに空文字列をそのまま返す。
  この関数自体は `Tests/GTAOverlayTests/ReadingCleanupTests.swift:1493-1499` で
  4通りの真偽表が既にテスト済み（今回変更なし）。

### 呼び出し側の retryFailed 有無（修正前の状態、8箇所）
救済済み（空なら同一呼び出し内でretryFailed:trueを使って再試行する方式が既にあった）:
- `addPlates`（plate/menu自動読み取りループ）`main.swift:5982` 相当 — 毎回無条件 `retryFailed: true`
- `reconcileMenu` `main.swift:6042-6045` 相当 — 1回目が空なら2回目を`retryFailed:true`
- `reconcilePhone`（missing message loop）`main.swift:6144-6146` 相当 — 同上
- instruction 系 `main.swift:5471-5473`, `5481-5483` 相当 — 同上

**救済なし（今回の実害、修正前）**:
- `main.swift:3299`（当時の行番号）手動読み取り（マニュアルスクリーン読み上げ、
  `.manualReading` 優先度）。1回のみ呼び、`retryFailed` 既定値 `false`。
- `main.swift:3764`（当時の行番号）本・雑誌ページの進行表示（autoReadingループ、
  `whole: bookMode`）。1回のみ呼び、`retryFailed` 既定値 `false`。
- `main.swift:6228`（当時の行番号）メッセージカード本文翻訳（`.instruction` 優先度）。
  1回のみ呼び、`retryFailed` 既定値 `false`。

## (2) 実害判定と修正

**実害あり**: 上記3箇所は「同一画面の再読み取り」「同一ページの再表示」
「同一メッセージカードの再検出」が起きるたびに `translateReadingBlock` を呼ぶが、
直近10分以内に一度空で失敗していると `value(for:)` がその空文字列をそのまま返し、
`shouldUseCachedReadingBlock` が「キャッシュを使う」と判定して**ネットワークに
一切触れずに**空を返す。自動読み取り側（addPlates/reconcileMenu/reconcilePhone）は
毎回同一呼び出し内でもう一度試すため影響を受けないが、この3箇所だけ
他の呼び出し元と不整合に「10分間無言で消え続ける」。特にreadingEngine明示plamo設定時は
`resolved(book:)`（`ReadingPrompt.swift:70-81`）がGemmaへもPlamo強制へも切り替えず
常に`.plamo`のまま、かつ`shouldRescueWholeChunkToPlamo`/Gemma救済はどちらも
`currentEngine != .gemma`/`!= .plamo` の条件で明示設定時は発火しないため、
一回の失敗がそのまま10分固定される確率が他エンジンより高い。

**修正方針**: 明示エンジンの尊重（a064017）やGemma/Plamo間の救済ロジック
（`shouldRescueWholeChunkToPlamo`, `shouldUseCachedReadingBlock`, TTL=600s自体）は
一切変更しない。上記3箇所を、既に他5箇所で使われている
「1回目が空文字列なら同一呼び出し内で`retryFailed: true`を付けてもう一度呼ぶ」
という既存の慣用パターンに揃えただけ（`retryFailed`はキャッシュ参照をバイパスする
だけで、エンジン選択には一切影響しない — `PlamoTranslator.swift:88`
`shouldSkipRecentFailure(retry:recentlyFailed:)` も同様にネットワーク層の
別キャッシュをバイパスするのみ）。

修正箇所（現在の行番号、`main.swift`）:
- 3299-3313: 手動読み取りループ内で `translation` を `var` 化、空なら
  `retryFailed: true` で再翻訳。
- 3763-3787: 自動読み取りの本/ページ分割ループで同様に `value` を再翻訳。
- 6250-6256: メッセージカード本文翻訳で同様に `bodyTranslation` を再翻訳。

## 境界テスト

呼び出し側が依存する唯一の判定関数 `shouldUseCachedReadingBlock(retryFailed:cachedIsEmpty:)`
は `Tests/GTAOverlayTests/ReadingCleanupTests.swift:1493-1499` で4通りの真偽表が
既にテスト済みで、今回の修正はその関数自体を変更していない（呼び出し側が
その既存契約どおりに`retryFailed: true`を使うようにしただけ）。
`translateReadingBlock` は実際の翻訳エンジン（Plamo/Gemmaサーバー）への接続を
要求するため、モデルサーバー起動禁止の制約下では呼び出し側の新規End-to-Endテストは
追加していない。TTL（600秒）自体も変更していないため、新規のTTL境界テストも
追加していない。

## 未確認事項
- 実画面での確認は未実施（禁止事項のためアプリ起動・再起動なし）。
  3箇所の修正により「再読み取り時に10分間無言のまま」という症状が解消されたことの
  目視確認はできていない。
- Gemma/Plamoサーバーが実際に空を返す頻度・原因（OCR品質、プロンプト内容等）は
  ログからの推定のみで、ライブ問い合わせによる再現検証はしていない。
