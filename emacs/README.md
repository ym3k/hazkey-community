# Emacsクライアント (hazkey.el)

Fcitx 5やIBusを経由せず、Emacsから直接`hazkey-community-server`を使って日本語を入力するクライアントです。  
ライブ変換、文節の区切り直し、候補の一覧表示に対応しています。ミニバッファやインクリメンタル検索でも使用できます。  

サーバはFcitx 5版・IBus版と共用します。辞書や学習データ、設定画面の内容もそのまま共有されます。  
サーバが起動していない場合は自動で起動し、Emacsを終了しても停止しません。  

## 必要なもの

- Emacs 29.1以降
- Hazkey Community (`hazkey-community-server`)

## インストール

CMakeで`-DENABLE_EMACS=ON`オプションを指定してビルドすると、`hazkey.el`も一緒にインストールされます。(デフォルト：OFF)  
インストール先は`<プレフィックス>/share/emacs/site-lisp/hazkey-community/`です。  
プレフィックスが`/usr`の場合は、通常は`load-path`の設定は不要です。  

ビルド方法は、[docs/build.md](../docs/build.md)を参照してください。  

このディレクトリの`hazkey.el`を直接使う場合は、`init.el`で`load-path`に追加します。  

```elisp
(add-to-list 'load-path "/path/to/hazkey-community/emacs")
```

## 設定

`init.el`に次のように書きます。  

```elisp
(require 'hazkey)

;; C-\ で日本語入力を切り替える
(setq default-input-method "japanese-hazkey")

;; [ひらがな]キーでON、[無変換]キーでOFFにする (任意)
(global-set-key [hiragana] #'hazkey-on)
(global-set-key [hiragana-katakana] #'hazkey-on)
(global-set-key [muhenkan] #'hazkey-off)
```

日本語入力がONの間は、モードラインに「葉」と表示されます。  

## キー操作

次のキーは、入力中だけ働きます。入力していない時は、Emacs本来の動作になります。  

| キー | 動作 |
|:---|:---|
| `RET` | 表示中の変換結果、または選択中の候補を確定 |
| `TAB` | 候補の一覧を表示、次の候補を選択 |
| `C-n` / `↓` | 次の候補 (一覧の表示中) |
| `C-p` / `↑` | 前の候補 (一覧の表示中) |
| `S-←` | 変換する文節を1文字縮める |
| `S-→` | 変換する文節を1文字延ばす (末尾まで延びている時は、最初の文節に戻る) |
| `DEL` | 1文字削除 |
| `C-g` | 入力を取り消す |
| `F6` | ひらがなに変換 |
| `F7` | カタカナに変換 |
| `F8` | 半角カタカナに変換 |
| `F9` | 全角英数に変換 (繰り返すと小文字・大文字・先頭のみ大文字に切り替え) |
| `F10` | 半角英数に変換 (同上) |

次のキーは、状態によって動作が変わります。  

| キー | 入力中 | 入力していない時 |
|:---|:---|:---|
| `SPC` | `TAB`と同じ | 空白を入力 (全角・半角は設定画面に従う) |
| `S-SPC` | 半角の空白を入力 | 半角の空白を入力 |
| 数字 | 数字を入力 (一覧の表示中は、その番号の候補を選択) | 数字を入力 |

## カスタマイズ

`M-x customize-group RET hazkey`で変更できます。  

| 変数 | デフォルト | 説明 |
|:---|:---:|:---|
| `hazkey-live-conversion` | `t` | `nil`にすると、Emacsでだけライブ変換を無効にする |
| `hazkey-candidates-per-page` | `3` | 候補の一覧に1度に表示する数 |
| `hazkey-server-executable` | `"hazkey-community-server"` | 起動するサーバの名前またはパス |

色は、`hazkey-faces`グループのフェイスで変更できます。  

次の項目は、Hazkey Communityの設定画面 (`hazkey-community-settings`) に従います。  

- 数字・記号・引用符・括弧・句読点・空白の全角と半角
- テンキーの入力方法
- ライブ変換の有無と、始まる文字数

ただし、半角数字に挟まれた`.`と`,`は、設定に関わらず半角になります。(例：`3.14`、`1,000`)  
次の数字を入力した時点で半角に変わるため、文末の「。」には影響しません。  

## 制限

- `[Shift]`の単独押下による直接入力への切り替えには対応していません。
- `hazkey.el`を更新した時は、Emacsを再起動してください。`load-library`で読み直しても、キー割り当ての変更は反映されません。
