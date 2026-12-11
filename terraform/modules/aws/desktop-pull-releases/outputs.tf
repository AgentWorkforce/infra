output "bucket_name" {
  description = "The pull-releases bucket."
  value       = aws_s3_bucket.releases.bucket
}

output "bucket_region" {
  description = "The bucket's region (relay-app's PULL_RELEASES_AWS_REGION variable)."
  value       = aws_s3_bucket.releases.region
}

output "pull_s3_uris" {
  description = "Each reader profile's PULL_RELEASES_S3_URI (relay-app desktop-<profile> environment secret)."
  value       = { for profile in keys(var.readers) : profile => "s3://${aws_s3_bucket.releases.bucket}/pull/${profile}/" }
}

output "publisher_role_arn" {
  description = "PULL_RELEASES_AWS_ROLE_ARN for the publishing environments; null when publisher.create is false."
  value       = var.publisher.create ? aws_iam_role.publisher[0].arn : null
}
