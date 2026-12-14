# secrets/

pg_ducklake の認証は **GCS HMAC** です。キーは `.env` の `GCS_KEY_ID` / `GCS_SECRET` に置きます。

pg_lake の `secrets/gcp-sa.json`（ADC）は使いません。ここに JSON を置く必要はありません。

HMAC は GCS バケットの相互運用性設定で発行します。PoC に必要な権限（最小）:

- `storage.objects.create`
- `storage.objects.get`
- `storage.objects.delete`
- `storage.objects.list`

またはバケットに `roles/storage.objectAdmin`。

プレフィックスは `gs://<bucket>/pg-ducklake/` とし、pg_lake の `.../pg-lake/` と重ねないこと。
