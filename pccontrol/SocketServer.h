#ifndef SERVER_H
#define SERVER_H

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

#define PORT 6000
#define ADDR "0.0.0.0"

void socketServer(void);
int notifyClient(UInt8 *msg, CFWriteStreamRef client);
int notifyClientData(const UInt8 *data, CFIndex length, CFWriteStreamRef client);
int notifyClientDataParts(const UInt8 *firstData, CFIndex firstLength,
                          const UInt8 *secondData, CFIndex secondLength,
                          CFWriteStreamRef client);
typedef void (^ZXSocketAsyncWorkToken)(void);

BOOL zxSocketClientIsLoopback(CFWriteStreamRef client);
BOOL zxSocketClientIsOpen(CFWriteStreamRef client);
void zxSocketCloseClient(CFWriteStreamRef client);
ZXSocketAsyncWorkToken zxSocketBeginAsyncWork(CFWriteStreamRef client);

#endif

