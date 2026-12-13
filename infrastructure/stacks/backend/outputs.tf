output "state_bucket" { value = aws_s3_bucket.tfstate.bucket }
output "lock_table"   { value = aws_dynamodb_table.tflock.name }
output "kms_key_arn"  { value = aws_kms_key.tfstate.arn }
