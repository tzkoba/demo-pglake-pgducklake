# secrets/gcp-sa.json の作成手順

この JSON / ADC（`credential_chain`）経路は未検証である（おそらく pg_lake 側の問題）。参考として残す。この検証構成で必須なのは `.env` の GCS HMAC（`GCS_KEY_ID` / `GCS_SECRET`）である。

本書は `poc/pg-lake/secrets/gcp-sa.json` を Google Cloud コンソールで用意する手順である。  
前提: **GCS バケットは作成済み**で、**サービスアカウントは未作成**。

この JSON は手で書く設定ではない。サービスアカウントの鍵ファイルをダウンロードし、名前を変えて所定の場所に置く。

配置先（compose がこのパスでマウントする）:

```text
poc/pg-lake/secrets/gcp-sa.json
```

プロジェクトは **バケットがあるプロジェクト** を選ぶ。`.env` の `GCS_LOCATION_PREFIX`（例: `gs://my-poc-bucket/pg-lake/`）と、権限を付けるバケットを一致させる。

---

## 1. サービスアカウントを作る

1. [Google Cloud コンソール](https://console.cloud.google.com/) を開く
2. 画面上のプロジェクト選択で、バケットがあるプロジェクトを選ぶ
3. 左メニュー **IAM と管理** → **サービス アカウント**  
   （メニューが折りたたまれているときは「≡」→「IAM と管理」）
4. **サービス アカウントを作成**
5. 入力例:
   - **サービス アカウント名**: `pg-lake-poc`（任意）
   - **サービス アカウント ID**: 自動入力でよい
   - **説明**: `pg_lake PoC GCS access` など
6. **作成して続行**
7. 「このサービス アカウントにプロジェクトへのアクセスを許可する」は **スキップしてよい**  
   （プロジェクト全体の権限は不要。次節でバケットだけに付ける）
8. 「ユーザーにこのサービス アカウントへのアクセスを許可」も **完了** でよい
9. 一覧に `pg-lake-poc@<プロジェクトID>.iam.gserviceaccount.com` が出ていることを確認する。このメールアドレスを後で使う

---

## 2. 既存バケットに権限を付ける

PoC に必要なのはオブジェクトの作成・取得・削除・一覧である。バケット単位で **Storage Object Admin**（`roles/storage.objectAdmin`）を付ける。

1. 左メニュー **Cloud Storage** → **バケット**
2. `.env` の `GCS_LOCATION_PREFIX` に書いたバケットをクリック
3. タブ **権限**
4. **アクセスを許可**（または **プリンシパルを追加**）
5. 入力:
   - **新しいプリンシパル**: 手順 1 のサービスアカウントメール  
     例: `pg-lake-poc@<プロジェクトID>.iam.gserviceaccount.com`
   - **ロール**: **Storage Object Admin**  
     （日本語 UI では「Cloud Storage」→「ストレージ オブジェクト管理者」）
6. **保存**
7. 権限一覧に、その SA とストレージ オブジェクト管理者が出ていればよい

個別権限で足りる場合の最小セット:

- `storage.objects.create`
- `storage.objects.get`
- `storage.objects.delete`
- `storage.objects.list`

プロジェクト全体に `Storage Admin` を付ける必要はない。

---

## 3. JSON 鍵を発行して配置する

1. 左メニュー **IAM と管理** → **サービス アカウント**
2. 作った SA をクリック
3. タブ **キー**
4. **鍵を追加** → **新しい鍵を作成**
5. キーのタイプ **JSON** を選んで **作成**
6. ブラウザが JSON をダウンロードする（名前はだいたい `<プロジェクト>-<ランダム>.json`）
7. 中身は編集せず、ファイル名だけ変えて次に置く

```text
poc/pg-lake/secrets/gcp-sa.json
```

先頭付近が `"type": "service_account"` になっていれば正しい。

組織ポリシーでサービスアカウントキー作成が禁止されていると、手順 5 でエラーになる。その場合はプロジェクト管理者にキー作成の許可を頼む。この PoC の compose は JSON 鍵マウントが前提である。

---

## 4. 置いたあとの確認

手元の `poc/pg-lake` で:

```bash
ls -l .env secrets/gcp-sa.json
grep '^GCS_LOCATION_PREFIX=' .env
python3 -c "import json; d=json.load(open('secrets/gcp-sa.json')); print(d.get('type'), d.get('client_email'))"
```

- `GCS_LOCATION_PREFIX` が `gs://<bucket>/pg-lake/` で終わること（末尾 `/` 必須）
- `type` が `service_account` で、`client_email` が出ること
- `private_key` は表示しない

このファイルは gitignore 対象である。コミットしない。

HMAC（`.env` の `GCS_KEY_ID` / `GCS_SECRET`）が、この検証構成では必須である。上の JSON / ADC は未検証（おそらく pg_lake 側の問題）で、参考として残している。
