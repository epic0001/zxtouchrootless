//
//  RunShellCommandIntentHandler.m
//  shortcutext
//
//  Created by Jason on 2021/2/8.
//

#import "RunShellCommandIntentHandler.h"

@implementation RunShellCommandIntentHandler

@synthesize springBoardSocket;

static NSString *ZXDecodeBase64UTF8(NSString *encoded) {
    if (!encoded || encoded.length == 0) {
        return @"";
    }
    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:encoded options:0];
    if (!decoded) {
        return encoded;
    }
    return [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding] ?: @"";
}

- (void)handleRunShellCommand:(nonnull RunShellCommandIntent *)intent completion:(nonnull void (^)(RunShellCommandIntentResponse * _Nonnull))completion {
    RunShellCommandIntentResponse *response;
    if ([self.springBoardSocket isConnected])
    {
        NSArray *dataArray = @[intent.command];
        [self.springBoardSocket send:[SocketDataHandler formatSocketData:TASK_RUN_SHELL data:dataArray]];
        NSString* returnData = [self.springBoardSocket recvLine];
        
        response = [[RunShellCommandIntentResponse alloc] initWithCode:RunShellCommandIntentResponseCodeSuccess userActivity:nil];

        NSString *trimmed = [returnData hasSuffix:@"\r\n"]
            ? [returnData substringToIndex:returnData.length - 2]
            : returnData;
        NSArray* returnDataArr = [trimmed componentsSeparatedByString:@";;"];
        
        response.result = [[TaskResult alloc] initWithIdentifier:@"com.zjx.zxtouch.shortcutext.types.task-result" displayString:NSLocalizedString(@"taskResultDisplayString", nil)];
        
        
        if (returnDataArr.count > 0 && [returnDataArr[0] isEqualToString:@"0"])
        {
            response.result.success = @(YES);
            if (returnDataArr.count >= 4) {
                response.result.info = @[
                    returnDataArr[1],
                    ZXDecodeBase64UTF8(returnDataArr[2]),
                    ZXDecodeBase64UTF8(returnDataArr[3])
                ];
            } else if (returnDataArr.count > 1) {
                response.result.info = [returnDataArr subarrayWithRange:NSMakeRange(1, returnDataArr.count - 1)];
            } else {
                response.result.info = @[];
            }
        }
        else
        {
            response.result.success = @(NO);
            if (returnDataArr.count > 1) {
                response.result.info = [returnDataArr subarrayWithRange:NSMakeRange(1, returnDataArr.count - 1)];
            } else {
                response.result.info = @[];
            }
        }
    }
    else
    {
        response = [[RunShellCommandIntentResponse alloc] initWithCode:RunShellCommandIntentResponseCodeFailure userActivity:nil];
        response.error = @"Unable to connect to the springboard";
    }
     
    completion(response);
}

- (void)resolveCommandForRunShellCommand:(nonnull RunShellCommandIntent *)intent withCompletion:(nonnull void (^)(INStringResolutionResult * _Nonnull))completion {
    INStringResolutionResult *result;
    
    if (intent.command)
    {
        result = [INStringResolutionResult successWithResolvedString:intent.command];
    }
    else
    {
        result = INStringResolutionResult.unsupported;
    }
        
    completion(result);
}

- (nonnull id)initWithSocketInstance:(nonnull Socket *)springBoardSocket {
    self = [super init];
    if (self)
    {
        self.springBoardSocket = springBoardSocket;
    }
    return self;
}

@end
