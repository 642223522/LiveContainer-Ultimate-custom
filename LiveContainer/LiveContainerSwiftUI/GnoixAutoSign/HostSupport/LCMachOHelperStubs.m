// LCMachOHelperStubs.m — 缝合怪 V52
// LCMachOHelper 引用的 Gnoix 宿主符号桩（容器重启/启动日志
// 在缝合怪由既有机制负责，这里无操作）。
#import <Foundation/Foundation.h>
#include <stdbool.h>

void GnoixWriteContainerBootLog(NSString *message) {
    NSLog(@"[LCMachOHelper] %@", message);
}

void GnoixLCContainerSetInternalRelaunch(bool active) {
    (void)active;
}
