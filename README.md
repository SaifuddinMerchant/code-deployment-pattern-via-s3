# Deploy to AWS China from GitHub using Amazon S3

This sample demonstrates a two-pipeline deployment pattern for teams that need to deploy to AWS China when their China pipeline cannot trigger directly from GitHub. A GitHub push starts an AWS CodePipeline in the US. That pipeline uploads a ZIP of the commit to an Amazon S3 bucket in AWS China. The upload produces an S3 event in China that starts a second CodePipeline, which builds and deploys a Java 21 Lambda function.

```text
US (commercial AWS)
  GitHub push → CodeConnections → cd-pattern-via-s3-publisher-pipeline → CodeBuild packages source
                                                        |
                                               Upload source ZIP
                                                        |
                                                        v
AWS China
  S3 (cd-pattern-via-s3-source.zip) → EventBridge → cd-pattern-via-s3-destination-pipeline → Lambda
```

## How the handoff works

1. **Package and publish in the US.** The [US pipeline](cd-pattern-via-s3-publisher-pipeline/app.ts) uses an AWS CodeConnections connection to receive pushes to the configured GitHub branch. CodeBuild uses `git archive` to package the checked-out commit and destination credentials from Secrets Manager to upload it as `cd-pattern-via-s3-source.zip` in China.
2. **Start deployment in China.** The destination bucket has versioning and EventBridge notifications enabled. An EventBridge rule in the [China pipeline stack](cd-pattern-via-s3-destination-pipeline/app.ts) matches S3 `Object Created` events for that bucket and exact key, then starts `cd-pattern-via-s3-destination-pipeline`.
3. **Build and deploy in China.** The deployment pipeline reads the ZIP from the local S3 bucket, compiles the Java 21 handler, synthesizes the CDK app, and deploys the Lambda function to the Dev stage. To invoke the function, use the separate command in [Verify](#verify).

The S3 object is the handoff between the AWS partitions. The ZIP carries the source, and the object creation event provides the deployment trigger on the China side. You can also run the sample entirely in commercial AWS to exercise the same two-pipeline flow.

## Prerequisites

Install Git, AWS CLI v2, and Node.js 22. Configure AWS CLI profiles with permission to provision the shared resources and deploy the CDK stacks. Bootstrap the destination and publisher account and region pairs for CDK before setup.

In the publisher account and region, create or reuse an AWS CodeConnections connection for GitHub. In the AWS console, complete the GitHub authorization and grant the GitHub App access to the source repository. Copy the connection ARN once the status is AVAILABLE. A connection created by the CLI remains PENDING until you complete the console step. [AWS GitHub connection instructions](https://docs.aws.amazon.com/dtconsole/latest/userguide/connections-create-github.html)

Commit the project before running setup because the destination seed upload uses the local HEAD commit. Push the deployment files to the configured GitHub branch before setup because the publisher can run as soon as it is deployed.

## Set up both pipelines

From the repository root in PowerShell, provide the profiles, regions, and available connection ARN.

```powershell
$pattern = @{
    DestinationProfile = 'YOUR_DESTINATION_PROFILE'
    DestinationRegion  = 'YOUR_BUCKET_REGION'
    PublisherProfile   = 'YOUR_US_PROFILE'
    PublisherRegion    = 'YOUR_US_REGION'
}
.\setup-pattern.ps1 @pattern -GitHubConnectionArn 'YOUR_CONNECTION_ARN'
```

The publisher defaults to `SaifuddinMerchant/code-deployment-pattern-via-s3` on `main`. Pass `-GitHubOwner`, `-GitHubRepository`, and `-GitHubBranch` to select your source. To update a publisher stack deployed before the rename, pass `-GitHubRepository code-deployment-pattern-via-s3` explicitly. Approve the CDK changes when prompted.

Setup creates or reuses the source bucket, IAM user, and publisher-side secret, then deploys the destination pipeline before the publisher pipeline. For a new IAM user, setup adds a policy allowing uploads only to `cd-pattern-via-s3-source.zip`. An existing user must already have that permission. Setup uses the fixed bucket name `cd-pattern-via-s3-source-bucket`, which must be available in the destination AWS partition or owned by the destination account in the specified region. A rerun reuses an existing destination pipeline so it can continue managing its own stack.

To test the destination trigger independently, upload a later local commit directly to the source bucket.

```powershell
$env:AWS_PROFILE = $pattern.DestinationProfile
.\deploy.ps1 -Region $pattern.DestinationRegion
```

## Verify

After a push to the configured GitHub branch, check that the US pipeline's Publish stage succeeds and that a new China pipeline execution starts.

```powershell
aws codepipeline get-pipeline-state --name cd-pattern-via-s3-publisher-pipeline --region YOUR_US_REGION --profile YOUR_US_PROFILE
aws codepipeline get-pipeline-state --name cd-pattern-via-s3-destination-pipeline --region YOUR_BUCKET_REGION --profile YOUR_DESTINATION_PROFILE
```

After the Dev stage succeeds, invoke the function in the destination account:

```powershell
$log = aws lambda invoke --function-name cd-pattern-via-s3-lambda --region YOUR_BUCKET_REGION --profile YOUR_DESTINATION_PROFILE --log-type Tail --query LogResult --output text "$env:TEMP\cd-pattern-via-s3-lambda-response.txt"
[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($log))
```

Look for `cd-pattern-via-s3-lambda - Automated deploy from GitHub` in the logs.

## Cleanup

After pipeline executions finish, run teardown with the same profiles and regions used for setup. The profiles need permission to list and delete the corresponding CloudFormation stacks and check their deletion status.

```powershell
.\teardown-pattern.ps1 @pattern -WhatIf
.\teardown-pattern.ps1 @pattern
```

Teardown prompts before deleting the publisher pipeline, destination pipeline, and `Dev-Application` stacks, in that order. It waits for each deletion before removing the access keys, IAM policy and user, and the source bucket and its source ZIP versions and delete markers. The secret is scheduled for deletion after seven days. Clean up the CodeConnections connection and any retained stack resources separately.
