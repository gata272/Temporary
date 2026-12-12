# IPA／ZIP出荷前検査

IPAやプロジェクトZIPを放り込むと、拡張の混入・空白アイコン・scheme不一致・秘密情報の混入まで検査するツール。LiveContainer／GHUploader前提の判定をします。

## Web版（GitHub Pages）

https://gata272.github.io/Temporary/

単一の `index.html` で動きます。外部CDN・外部フォント・外部画像は使っていません。
入力や読み込んだファイルはブラウザ内でのみ処理され、サーバーへ送信されません
（外部APIを使う機能がある場合は、画面内にその旨を明記しています）。

## IPA版

`ios/` 以下にSwiftUIアプリのソースがあります。GitHub Actions（`.github/workflows/build-ipa.yml`）が
未署名IPAをビルドし、成果物として添付します。タグ（`v*`）を打つとReleaseにも添付されます。
受け取ったIPAはLiveContainerへ入れて使ってください。アイコンはビルド時に生成されます。

## データ

記録や設定は端末内（ブラウザのlocalStorage／アプリ内保存）のみです。
大事な記録は各アプリの書き出し機能でJSON等に保存してください。

## 兄弟アプリ

- [長文マイニング](https://github.com/gata272/Temporary2)
- [聴取考古学](https://github.com/gata272/Temporary3)
- [ガチャ履歴メモ](https://github.com/gata272/Temporary4)
- [配布ソース生成](https://github.com/gata272/Temporary5)
- [全曲制覇率](https://github.com/gata272/Temporary6)
