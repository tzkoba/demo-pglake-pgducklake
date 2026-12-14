# secrets/

Place the GCS service account JSON here as:

```text
gcp-sa.json
```

コンソールでのサービスアカウント作成と JSON 鍵の発行手順は [docs/setup-gcp-sa.md](../docs/setup-gcp-sa.md)。

Required IAM on the target bucket (minimum for this PoC):

- `storage.objects.create`
- `storage.objects.get`
- `storage.objects.delete`
- `storage.objects.list`

Or role `roles/storage.objectAdmin` on the bucket.
