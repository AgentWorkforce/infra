output "bucket_name" {
  description = "The pull-releases bucket."
  value       = aws_s3_bucket.releases.bucket
}

output "bucket_region" {
  description = "The bucket's region (relay-app's PULL_RELEASES_AWS_REGION variable)."
  value       = aws_s3_bucket.releases.region
}

output "pull_s3_uris" {
  description = "Each reader profile's PULL_RELEASES_S3_URI (relay-app `desktop-<profile>` environment secret)."
  value       = { for profile in keys(var.readers) : profile => "s3://${aws_s3_bucket.releases.bucket}/pull/${profile}/" }
}

output "publisher_role_arns" {
  description = "Each profile's PULL_RELEASES_AWS_ROLE_ARN (relay-app `desktop-<profile>` environment secret); empty when publisher.create is false."
  value       = { for profile, role in aws_iam_role.publisher : profile => role.arn }
}
