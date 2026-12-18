//
//  Localization.m
//  LiveContainer
//
//  Created by s s on 2024/9/21.
//
#import "Localization.h"
#import "LCSharedUtils.h"

@implementation NSString (Localization)

+ (NSArray<NSBundle *> *)lcLanguageBundles {
    static NSArray<NSBundle *> *bundles;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSBundle *host = NSUserDefaults.lcMainBundle ?: NSBundle.mainBundle;
        if ([host.bundleURL.pathExtension isEqualToString:@"appex"]) {
            NSURL *appURL = host.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
            host = [NSBundle bundleWithURL:appURL] ?: host;
        }
        NSMutableArray<NSBundle *> *result = [NSMutableArray array];
        NSArray<NSString *> *languages = @[LCSharedUtils.appLanguage, @"en"];
        for (NSString *language in languages) {
            NSURL *URL = [host.bundleURL URLByAppendingPathComponent:[language stringByAppendingString:@".lproj"]];
            NSBundle *bundle = [NSBundle bundleWithURL:URL];
            if (bundle && ![result containsObject:bundle]) {
                [result addObject:bundle];
            }
        }
        bundles = [result copy];
    });
    return bundles;
}

- (NSString *)localized {
    NSString *missing = @"__LiveContainerMissingLocalization__";
    for (NSBundle *bundle in NSString.lcLanguageBundles) {
        NSString *message = [bundle localizedStringForKey:self value:missing table:nil];
        if (![message isEqualToString:missing]) {
            return message;
        }
    }
    return self;
}

// Instance method for localization with format
- (NSString *)localizeWithFormat:(NSString*)arg1, ... {
    va_list args;
    va_start(args, arg1);
    NSString *formattedString = [NSString localizedStringWithFormat:[self localized], arg1, args];
//    NSString *formattedString = [[NSString alloc] localized:[self localized] arguments:arg1, args];
    va_end(args);
    return formattedString;
}

@end
