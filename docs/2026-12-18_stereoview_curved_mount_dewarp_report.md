# Stereoview 湾曲補正（Stage 0.5 Curved Mount Dewarp）総合技術レポート

- **作成日**: 2026-12-18
- **対象アプリ**: ViewStereo（Stage 0.5 湾曲平面化エンジン `StereoCardDewarper`）
- **対象ファイル**:
  - `Sources/ViewStereo/Models/StereoCardMountAnalyzer.swift`
  - `Sources/ViewStereo/Models/StereoCardInteractiveSAM.swift`
  - `Sources/ViewStereo/Models/StereoWorkbenchSession.swift`
  - `Sources/ViewStereo/Models/StereoPreviewCache.swift`
  - `Sources/ViewStereo/Models/WorkspaceFolderSettings.swift`
  - `Sources/ViewStereo/Views/StereoCardWorkbenchView.swift`

---

## 1. 背景と課題

19世紀末〜20世紀初頭に量産されたヴィンテージ・ステレオビューカード（Stereoview）の多くは、立体視時の視野周辺歪みを抑え強度を高めるため、台紙全体が水平方向に円筒状に湾曲した **Curved Mount（湾曲台紙）** を採用している。これらをフラットベッドスキャナやカメラで平面デジタル化すると、以下の幾何歪みが発生する。

1. **正規 Curved Mount（水平湾曲）による歪み**
   - カード左右端へ向かうほど $\cos\theta$ による水平方向の投影圧縮が生じ、そのまま左右印画紙を切り出して立体視すると水平スケールの非対称や過剰な視差（偽視差）を引き起こす。
   - 俯瞰・仰角撮影時には上下辺が弓なり（アーチ状）に湾曲する。
2. **経年劣化による短辺（左右辺）凹湾曲・キャンセル個体**
   - 保管環境（湿度変化や紙の収縮）により、印画紙面側へ短辺（左右辺）が凹に湾曲（鼓型／片側くびれ）し、本来の水平湾曲が物理的にキャンセルされた個体が存在する。
   - こうした個体に対して従来の水平円筒モデル（例：$\theta_x = 16^\circ$）を適用すると、かえって逆歪み・視差悪化を招く。

本システム（Stage 0.5: `StereoCardDewarper`）は、**2 軸等弧長円筒面モデル＋4 辺アーチ（8 点ケージ）＋4 隅ホモグラフィ**により、正規 Curved Mount と経年劣化による短辺凹キャンセル個体（両側鼓型・左右非対称個体）の双方を非破壊で平面化し、後段の左右切り抜き・7-DoF 再整準へシームレスに橋渡しする。

---

## 2. データモデル・後方互換性・キャッシュ署名

### 2.1 `DewarpCurvatureAxis` と `CardDewarpParams`

```swift
public enum DewarpCurvatureAxis: String, Codable, Equatable, Sendable {
    case horizontal // 正規の水平湾曲
    case vertical   // 経年劣化による短辺凹キャンセル垂直湾曲
}
```

| フィールド | 型 | デフォルト値 | 役割 |
| :--- | :--- | :--- | :--- |
| `isEnabled` | `Bool` | `false` | Stage 0.5 補正の有効フラグ |
| `corners` | `[CGPoint]` | `[TL, TR, BR, BL]` | 元画像正規化座標 $[0, 1]^2$ における仮想 4 隅 |
| `topArch` / `bottomArch` | `Double` | `0.0` | 上辺／下辺中央の $+Y$ 弓なり量（正規化高さ比） |
| `thetaMaxDeg` | `Double` | `0.0` | 水平円筒面の開き半角 $\theta_x \in [0^\circ, 30^\circ]$ |
| `autoThetaMax` | `Bool` | `true` | `topArch` / `bottomArch` から $\theta_x$ を自動連動するか |
| `leftArch` | `Double` | `0.0` | 左辺中央の $+X$ 変位（$+$ が内側くびれ） |
| `rightArch` | `Double` | `0.0` | 右辺中央の $+X$ 変位（$-$ が内側くびれ） |
| `thetaYMaxDeg` | `Double` | `0.0` | 垂直円筒面の開き半角 $\theta_y \in [0^\circ, 30^\circ]$ |
| `autoThetaYMax` | `Bool` | `false` | `leftArch` / `rightArch` から $\theta_y$ を自動連動するか |
| `curvatureAxis` | `DewarpCurvatureAxis` | `.horizontal` | UI 表示・自動検出の主湾曲軸 |
| `previewFlattened` | `Bool` | `false` | ワークベンチでの平面化プレビュー表示（永続化時は常に `false`） |

### 2.2 後方互換性と同一性判定

- **Codable 後方互換**: `init(from:)` を明示実装し、すべてのフィールドを `decodeIfPresent` + 規定デフォルト値で復元する。既存の `ViewStereo_Settings.json` および `.vstereo` ファイルをそのまま読み込み可能。
- **`isIdentity`**: 4 隅がデフォルト位置から $10^{-4}$ 未満、かつ $|topArch|, |bottomArch|, |leftArch|, |rightArch| < 10^{-4}$、かつ実効角 $\theta_x < 0.05^\circ, \theta_y < 0.1^\circ$ のとき恒等変換とみなす。
- **`isEffectivelyEqual(to:)`**: `previewFlattened` の表示切替を除いた実質的な補正内容（4 隅・4 辺アーチ・実効 $\theta_x, \theta_y$）を比較し、ワークベンチの未適用バッジ（`hasUnappliedDewarpChanges`）を正確に判定する。

### 2.3 プレビューキャッシュ署名の完全互換

`StereoPreviewCache.makeRecipeSignature` が参照する `CardDewarpParams.recipeSignatureFragment` は以下の通り生成される：

- 垂直軸パラメータがすべてゼロ（$|leftArch| < 10^{-4} \land |rightArch| < 10^{-4} \land \theta_y < 0.1^\circ$）の場合：
  ```text
  dewarp:<x0>,<y0>,...,<x3>,<y3>|<topArch>,<bottomArch>,<thetaX>
  ```
  → **既存カードのキャッシュ署名と 100% 完全一致**し、不要なキャッシュ再生成を防ぐ。
- 垂直軸パラメータのいずれかが非ゼロの場合のみ末尾に追記：
  ```text
  ...|v:<leftArch>,<rightArch>,<thetaY>
  ```

---

## 3. 2 軸等弧長・8 点ケージの数学モデル

### 3.1 出力正規化座標 $(u, v) \in [-1, 1]^2$ からの逆写像

`StereoCardDewarper.mapOutputToSource(u:v:params:homography:)` および全ワープ処理（`dewarpCGImage` / `dewarpRGB` / `dewarpMask`）は、完全同一の数式を使用する。

1. **水平等弧長変換**（$\theta_x = \min(\max(|\theta_{x,\text{eff}}|, 0), 30^\circ)$ をラジアン化）：
   - $\theta_x \ge 10^{-4}$ のとき：
     $$x_{\text{cyl}} = \frac{\sin(u \theta_x)}{\sin(\theta_x)}, \quad z_x = \frac{\cos(u \theta_x) - \cos(\theta_x)}{1 - \cos(\theta_x)}$$
   - $\theta_x < 10^{-4}$ のとき（安全縮退）：
     $$x_{\text{cyl}} = u, \quad z_x = 1 - u^2$$

2. **垂直等弧長変換**（$\theta_y = \min(\max(|\theta_{y,\text{eff}}|, 0), 30^\circ)$ をラジアン化）：
   - $\theta_y \ge 10^{-4}$ のとき：
     $$y_{\text{cyl}} = \frac{\sin(v \theta_y)}{\sin(\theta_y)}, \quad z_y = \frac{\cos(v \theta_y) - \cos(\theta_y)}{1 - \cos(\theta_y)}$$
   - $\theta_y < 10^{-4}$ のとき（安全縮退）：
     $$y_{\text{cyl}} = v, \quad z_y = 1 - v^2$$

3. **4 辺アーチ合成**：
   $$u' = x_{\text{cyl}} + 2 z_y \left( \frac{1 - u}{2} \cdot \text{leftArch} + \frac{1 + u}{2} \cdot \text{rightArch} \right)$$
   $$v' = y_{\text{cyl}} + 2 z_x \left( \frac{1 - v}{2} \cdot \text{topArch} + \frac{1 + v}{2} \cdot \text{bottomArch} \right)$$

4. **4 隅ホモグラフィ逆投影**：
   $$\begin{bmatrix} x_h \\ y_h \\ w_h \end{bmatrix} = H \begin{bmatrix} u' \\ v' \\ 1 \end{bmatrix}, \quad (s_x, s_y) = \left( \frac{x_h}{w_h}, \frac{y_h}{w_h} \right)$$

> **既存モデルとの一致保証**: `leftArch == 0 && rightArch == 0 && thetaYMaxDeg == 0` のとき $y_{\text{cyl}} = v, u' = x_{\text{cyl}}$ となり、従来の水平 1 軸モデルと数学的に完全一致する。

### 3.2 2 軸出力サイズ算出

`StereoCardDewarper.outputSize(srcWidth:srcHeight:params:)` により、等弧長展開に伴う縦横の伸長率を共通算出する：

$$\text{scale}_x = \frac{\theta_x}{\sin(\theta_x)}, \quad \text{scale}_y = \frac{\theta_y}{\sin(\theta_y)}$$

（$\theta < 10^{-4}$ では $1 + \theta^2/6$ へテイラー展開で安全縮退）。これにより `dewarpRGB` / `dewarpMask` / `dewarpCGImage` および `StereoCardInteractiveSAM` のガイドマスク構築・`cardCanvasView` の `fitRect` すべてで座標系が一貫する。

---

## 4. Print-Anchored Auto-Dewarp と短辺凹キャンセル自動判別

`StereoCardDewarper.autoDetectParams(maskL:maskR:maskWidth:maskHeight:imageWidth:imageHeight:cardRGB:)` は、生セグメンテーションマスク（`rawSegMaskL/R`）および元カード RGB を基準に、以下 6 段階で自動推定を行う。

1. **中腹縦線 3 本のロバスト直線フィット**: 印画紙高さ 45%〜75% の左縁・中央仕切り線・右縁に対し、決定論的 RANSAC＋Huber IRLS で傾きを推定し、中央仕切り線に対する対称透視収束制約を適用。
2. **下端ライン 2 次曲線フィット**: 左右印画紙の下端（中央 70% 幅）を 1 本の 2 次曲線 $y(u) = a u^2 + b u + c$ で同時フィット。
3. **剛体パース外挿と物理制約ガード**: 水平傾き $\pm 5^\circ$、左右辺傾き差 $10^\circ$、ロール $\pm 8^\circ$、枠幅 $80\%$ 以上の物理制約を適用し、仮想 4 隅 `corners` を算出。
4. **上下アーチ算出**: $a$ から `bottomArch` を算出（デッドバンド $0.005$、クランプ $\pm 0.18$）。方式 A（`topArch = bottomArch`）により上端アーチ誤認や糸巻き歪みを防止。
5. **短辺（左右辺）2 次曲線フィットと誤検出防止ガード**:
   - **サンプリング優先度 (A)**: `cardRGB` が利用可能かつ 4 隅のうち 3 隅以上が均一スキャン背景である場合、背景との CIE Lab 色差（$\Delta E \ge 18.0$）で外周左右辺を探索（丸角を除いた中央 70%：$y \in [0.15, 0.85]$）。
   - **サンプリング優先度 (B / フォールバック)**: 外周が不鮮明な暗背景カード等では、`rawSegMaskL` 左縁・`rawSegMaskR` 右縁を使用。**深アーチ肩落ちの誤認を防ぐため**、中腹幅（高さ 55%〜85%）の 96% 到達行から推定上アーチ率を求め、サンプリング区間を $\max(0.45, \text{推定上アーチ率} + 0.08) \sim 0.92$（開始上限 $0.70$）へ引き上げている。
   - **モデル選択と片側ノイズガード**: 各辺で 2 次曲線 $x(v) = a v^2 + b v + c$ と直線の RMSE を比較し、直線比 25% 以上改善かつ $|\text{arch}| \ge 0.007$ の場合のみ採用。さらに、**ソース B（`print_mask`）使用時かつ片側のみ（反対側が 0%）のケース**では、局所ノイズや影による過大誤検出を防ぐため **RMSE 改善率閾値を 40%（$\text{rmseQuad} \le 0.60 \cdot \text{rmseLine}$）へ引き上げ、採用時も $|\text{arch}| \le 0.03$ でクランプ**する。
6. **短辺凹キャンセル個体判定**:
   $$S_{\text{horiz}} = \max(|\text{topArch}|, |\text{bottomArch}|)$$
   $$S_{\text{pinch}} = \frac{\max(0, \text{leftArch}) + \max(0, -\text{rightArch})}{2}$$
   $$S_{\text{vertMax}} = \max(|\text{leftArch}|, |\text{rightArch}|)$$
   $$\left( S_{\text{pinch}} \ge 0.008 \;\lor\; (S_{\text{vertMax}} \ge 0.012 \land S_{\text{horiz}} < 0.010) \right) \;\land\; S_{\text{vertMax}} > 1.25 \cdot S_{\text{horiz}}$$
   を満たす場合、**短辺凹キャンセル個体**と判定し以下を実行する：
   - `curvatureAxis = .vertical` へ切替
   - `thetaMaxDeg = 0.0` / `autoThetaMax = false` に強制（水平 $16^\circ$ 等の逆歪み防止）
   - 両側鼓型（`leftArch >= 0.007 && rightArch <= -0.007`）の場合は $\theta_y = \text{clamp}(\text{round}(450 \cdot S_{\text{pinch}}), 6^\circ, 18^\circ)$ を初期設定
   - `[DewarpAutoDetect]` ログおよび `session.statusBanner` へ「`短辺凹キャンセル検出 (左/右%, θx:0°, θy:°)`」を出力

---

## 5. ワークベンチ UI と非破壊パイプライン統合

- **8 点ケージと曲面メッシュ（`StereoCardWorkbenchView.dewarpCageOverlay`）**:
  - 4 隅ハンドル（アンバー）、上下辺中央ハンドル（シアン）、左右辺中央ハンドル（ミント：`u = ±1, v = 0`）の計 8 点を単一 `DragGesture` で捕捉し、`leftArch` / `rightArch` を独立ドラッグ操作可能。
  - 外周 4 辺すべておよび内部 8×8 メッシュを `mapOutputToSource` でサンプリング描画するため、ケージ形状と平面化結果が完全に一致する。
- **Step A インスペクター（「湾曲平面化」タブ）**:
  - 「`湾曲軸: [ 水平 (正規) | 垂直 (短辺凹) ]`」セグメントを追加。
  - 水平選択時は $\theta_x$ プリセット（`0° / 16° 標準 / 22° 強`）＋自動連動＋上辺／下辺湾曲スライダー、垂直選択時は $\theta_y$ プリセット（`0° / 12° 標準 / 18° 強`）＋自動連動＋左辺／右辺湾曲スライダーを表示。
- **Undo/Redo・リセット・再整準統合（`StereoWorkbenchSession`）**:
  - `WorkbenchSnapshot` が `CardDewarpParams` を丸ごと保持するため、すべての新パラメータ操作が Undo/Redo に対応。
  - `applyDewarpAndRealign()` で Stage 0.5 を非破壊適用し、Dewarp 後座標系での左右切り抜き・7-DoF 再整準・ガイド枠同期を一括実行。リセット時は `preDewarpGuideState` から元の枠・アーチ・傾きを完全復元する。

---

## 6. 検証結果と実機評価

### 6.1 単体検証（数学モデル・互換性）

- **Codable 後方互換**: 新フィールド欠落の旧 JSON デコードで規定デフォルト値が復元されることを確認。
- **キャッシュ署名互換**: 垂直軸ゼロ時は従来署名と完全一致、非ゼロ時のみ `|v:...` が付与されることを確認。
- **8 点ハンドル一致・縮退**: $\theta_x, \theta_y \to 0$ で NaN なく連続縮退し、4 隅＋4 辺中央の計 8 点が理論座標と $10^{-6}$ 以内で一致。
- **2 軸出力サイズ**: 水平のみ時は幅のみ伸長、垂直のみ時は高さのみ伸長することを確認。

### 6.2 実機テスト結果

| テスト個体 | 特徴 | 検証結果 |
| :--- | :--- | :--- |
| **Full Moon** (`stereoview-1899-vie...webp`) | 両側鼓型・短辺凹キャンセル個体 | 短辺凹キャンセル自動検出（$\theta_y: 7^\circ$, 左 $+1\%$, 右 $-2\%$）が的確に機能し、**総視差幅が 9.3% → 4.8% へ劇的に改善**。 |
| **8442534** / **9068070** | 正規 Curved Mount | 水平湾曲・垂直微調整ともに良好に動作し、視差・整準とも安定。 |
| **925348338** | 暗背景・深アーチ個体 | 初期実装では深アーチ肩落ち＋右端影ノイズにより右辺 $-4\%$ と誤検出し視差悪化（$-2.9\%\sim+4.4\% \to -5.5\%\sim+4.3\%$）。これを受け、**フォールバック B の開始位置引き上げ（$\max(0.45, \text{推定上アーチ率}+0.08)$）およびソース B 片側単独時の RMSE 改善率 40% 閾値＋$|\text{arch}| \le 0.03$ クランプ**を導入して再発を防止。 |

---

## 7. 今後の拡張余地

- 実機テストケース（Full Moon / AN 12 / 925348338 / 8442534 等）の回帰ベンチマーク用マスクデータセット化と自動 CI 検証。
- `ViewStereo` への `testTarget` 追加による `swift test` での継続的な境界単体テスト実行。
