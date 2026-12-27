import { App, Stack, Stage, pipelines, aws_lambda as lambda,
  aws_codebuild as build, aws_codepipeline_actions as actions, aws_s3 as s3,
  aws_events as events, aws_events_targets as targets } from 'aws-cdk-lib';
import { join } from 'node:path';

const app = new App();
const account = process.env.CDK_DEFAULT_ACCOUNT;
const region = process.env.CDK_DEFAULT_REGION;
if (!account || !region) throw new Error('Set AWS account and region before synthesis.');
const env = { account, region };
const stack = new Stack(app, 'cd-pattern-via-s3-destination-pipeline-stack', { env });
const bucket = s3.Bucket.fromBucketName(stack, 'SourceBucket',
  `cd-pattern-via-s3-source-bucket`);
const source = pipelines.CodePipelineSource.s3(bucket, 'cd-pattern-via-s3-source.zip', {
  trigger: actions.S3Trigger.NONE
});

const pipeline = new pipelines.CodePipeline(stack, 'Pipeline', {
  pipelineName: 'cd-pattern-via-s3-destination-pipeline',
  selfMutation: true,
  synth: new pipelines.CodeBuildStep('Synth', {
    input: source,
    buildEnvironment: { buildImage: build.LinuxBuildImage.STANDARD_7_0 },
    partialBuildSpec: build.BuildSpec.fromObject({
      phases: { install: { 'runtime-versions': { java: 'corretto21', nodejs: '22' } } }
    }),
    commands: [
      'mkdir -p build/classes',
      'javac --release 21 -d build/classes cd-pattern-via-s3-lambda/src/main/java/example/Handler.java',
      'jar --create --file build/cd-pattern-via-s3-lambda.jar -C build/classes .',
      'cd cd-pattern-via-s3-destination-pipeline',
      'npm ci',
      'npx cdk synth'
    ],
    primaryOutputDirectory: 'cd-pattern-via-s3-destination-pipeline/cdk.out'
  })
});

if (!app.node.tryGetContext('initialSetup')) {
const stage = new Stage(stack, 'Dev', { env });
const workload = new Stack(stage, 'Application');
new lambda.Function(workload, 'CdPatternViaS3Lambda', {
  functionName: 'cd-pattern-via-s3-lambda',
  runtime: lambda.Runtime.JAVA_21,
  handler: 'example.Handler::handleRequest',
  code: lambda.Code.fromAsset(join(__dirname, '../build/cd-pattern-via-s3-lambda.jar')),
  memorySize: 512
});
pipeline.addStage(stage);
}

pipeline.buildPipeline();
new events.Rule(stack, 'SourceObjectCreated', {
  eventPattern: {
    source: ['aws.s3'],
    detailType: ['Object Created'],
    detail: { bucket: { name: [bucket.bucketName] }, object: { key: ['cd-pattern-via-s3-source.zip'] } }
  },
  targets: [new targets.CodePipeline(pipeline.pipeline)]
});
