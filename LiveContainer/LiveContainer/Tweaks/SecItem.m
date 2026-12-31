//
//  SecItem.m
//  LiveContainer
//
//  Created by s s on 2024/11/29.
//
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import "utils.h"
#import <CommonCrypto/CommonDigest.h>
#import "../../litehook/src/litehook.h"
#import "LCSharedUtils.h"

extern void* (*msHookFunction)(void *symbol, void *hook, void **old);
OSStatus (*orig_SecItemAdd)(CFDictionaryRef attributes, CFTypeRef *result) = SecItemAdd;
OSStatus (*orig_SecItemCopyMatching)(CFDictionaryRef query, CFTypeRef *result) = SecItemCopyMatching;
OSStatus (*orig_SecItemUpdate)(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) = SecItemUpdate;
OSStatus (*orig_SecItemDelete)(CFDictionaryRef query) = SecItemDelete;
SecKeyRef (*orig_SecKeyCreateRandomKey)(CFDictionaryRef parameters, CFErrorRef *error) = SecKeyCreateRandomKey;
SecKeyRef (*orig_SecKeyCreateWithData)(CFDataRef keyData, CFDictionaryRef parameters, CFErrorRef *error) = SecKeyCreateWithData;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
OSStatus (*orig_SecKeyGeneratePair)(CFDictionaryRef query, SecKeyRef *publicKey, SecKeyRef *privateKey) = SecKeyGeneratePair;
#pragma clang diagnostic pop
NSString* accessGroup = nil;
NSString* containerId = nil;
// V94: 多开真隔离兜底。签名里没有 shared 访问组权限时，
// 以前直接放弃钩子，所有多开共用宿主默认钥匙串组，
// 登录全串成一个。现在不放弃：条目按容器命名空间
// （alis=容器 + service/account/server 加容器前缀），
// 没权限也各份隔离。
static BOOL useAccessGroup = YES;
static BOOL namespaceItems = NO;
static NSString* namespacePrefix = nil;

static void applyIsolation(NSMutableDictionary* dict, BOOL isKey) {
    // V98: 访问组和命名空间双保险。以前二选一：组权限
    // 在就只靠组，组一旦撞上（多开分配没覆盖到的路径）
    // 登录就串。现在 isolateAppGroup 的容器（多开强制）
    // 两样都加，组撞了条目也按容器分开。
    if(useAccessGroup) {
        dict[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    } else {
        [dict removeObjectForKey:(__bridge id)kSecAttrAccessGroup];
    }
    if(!namespaceItems) {
        return;
    }
    if(isKey) {
        id label = dict[(__bridge id)kSecAttrLabel];
        if([label isKindOfClass:NSString.class] &&
           ![label hasPrefix:namespacePrefix]) {
            dict[(__bridge id)kSecAttrLabel] =
                [namespacePrefix stringByAppendingString:label];
        }
        return;
    }
    dict[@"alis"] = containerId;
    for(id key in @[(__bridge id)kSecAttrService,
                    (__bridge id)kSecAttrAccount,
                    (__bridge id)kSecAttrServer,
                    (__bridge id)kSecAttrLabel]) {
        id value = dict[key];
        if([value isKindOfClass:NSString.class] &&
           ![value hasPrefix:namespacePrefix]) {
            dict[key] = [namespacePrefix stringByAppendingString:value];
        }
    }
}

static id stripNamespace(id obj) {
    if([obj isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary* copy = ((NSDictionary*)obj).mutableCopy;
        for(id key in @[(__bridge id)kSecAttrService,
                        (__bridge id)kSecAttrAccount,
                        (__bridge id)kSecAttrServer,
                        (__bridge id)kSecAttrLabel]) {
            id value = copy[key];
            if([value isKindOfClass:NSString.class] &&
               [value hasPrefix:namespacePrefix]) {
                copy[key] = [value substringFromIndex:namespacePrefix.length];
            }
        }
        return copy;
    }
    if([obj isKindOfClass:NSArray.class]) {
        NSMutableArray* copy = [NSMutableArray array];
        for(id item in (NSArray*)obj) {
            [copy addObject:stripNamespace(item)];
        }
        return copy;
    }
    return obj;
}

// V98 覆盖升级保登录：命名空间条目没找到时，回退读
// 升级前的旧条目（无前缀）。旧条目 Add 时都写了
// alis=容器，按 alis 只认自己那份——组撞过、条目
// 共用时也只有先写的那份能迁走，其余份重登一次，
// 不会再串。迁走后新写入走命名空间，旧条目留着
// 不删（回退旧版还能用）。
static NSMutableDictionary* legacyQuery(CFDictionaryRef query) {
    NSMutableDictionary *copy = ((__bridge NSDictionary *)query).mutableCopy;
    if(useAccessGroup) {
        copy[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    } else {
        [copy removeObjectForKey:(__bridge id)kSecAttrAccessGroup];
    }
    copy[@"alis"] = containerId;
    return copy;
}

OSStatus new_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    NSMutableDictionary *attributesCopy = ((__bridge NSDictionary *)attributes).mutableCopy;
    applyIsolation(attributesCopy, NO);
    // for keychain deletion in LCUI
    attributesCopy[@"alis"] = containerId;

    OSStatus status = orig_SecItemAdd((__bridge CFDictionaryRef)attributesCopy, result);
    if(status == errSecParam && useAccessGroup) {
        return orig_SecItemAdd(attributes, result);
    }
    
    return status;
}

OSStatus new_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)query).mutableCopy;
    applyIsolation(queryCopy, NO);
    OSStatus status = orig_SecItemCopyMatching((__bridge CFDictionaryRef)queryCopy, result);
    if(status == errSecParam && useAccessGroup) {
        // if this search don't support kSecAttrAccessGroup, we just use the original search
        return orig_SecItemCopyMatching(query, result);
    }
    if(status == errSecItemNotFound && namespaceItems) {
        status = orig_SecItemCopyMatching((__bridge CFDictionaryRef)legacyQuery(query), result);
        return status;
    }
    if(status == errSecSuccess && namespaceItems && result && *result) {
        id stripped = stripNamespace((__bridge id)*result);
        if(stripped != (__bridge id)*result) {
            CFRelease(*result);
            *result = (__bridge_retained CFTypeRef)stripped;
        }
    }

    return status;
}

OSStatus new_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) {
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)query).mutableCopy;
    applyIsolation(queryCopy, NO);

    NSMutableDictionary *attrCopy = ((__bridge NSDictionary *)attributesToUpdate).mutableCopy;
    applyIsolation(attrCopy, NO);

    OSStatus status = orig_SecItemUpdate((__bridge CFDictionaryRef)queryCopy, (__bridge CFDictionaryRef)attrCopy);

    if(status == errSecItemNotFound && namespaceItems) {
        // 旧条目还没迁走：按 alis 更新自己那份旧条目。
        NSMutableDictionary *legacyAttr = ((__bridge NSDictionary *)attributesToUpdate).mutableCopy;
        [legacyAttr removeObjectForKey:(__bridge id)kSecAttrAccessGroup];
        return orig_SecItemUpdate((__bridge CFDictionaryRef)legacyQuery(query),
                                  (__bridge CFDictionaryRef)legacyAttr);
    }
    if(status == errSecParam && useAccessGroup) {
        return orig_SecItemUpdate(query, attributesToUpdate);
    }
    
    return status;
}

OSStatus new_SecItemDelete(CFDictionaryRef query){
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)query).mutableCopy;
    applyIsolation(queryCopy, NO);
    OSStatus status = orig_SecItemDelete((__bridge CFDictionaryRef)queryCopy);
    if(status == errSecItemNotFound && namespaceItems) {
        // 登出删旧条目：只删 alis 是自己那份。
        return orig_SecItemDelete((__bridge CFDictionaryRef)legacyQuery(query));
    }
    if(status == errSecParam && useAccessGroup) {
        return orig_SecItemDelete(query);
    }
    
    return status;
}

SecKeyRef new_SecKeyCreateRandomKey(CFDictionaryRef parameters, CFErrorRef *error) {
    NSMutableDictionary *paramsCopy = ((__bridge NSDictionary *)parameters).mutableCopy;
    applyIsolation(paramsCopy, YES);
    SecKeyRef key = orig_SecKeyCreateRandomKey((__bridge CFDictionaryRef)paramsCopy, error);
    if(!key && error && *error && useAccessGroup) {
        CFRelease(*error);
        *error = NULL;
        key = orig_SecKeyCreateRandomKey(parameters, error);
    }
    
    return key;
}

SecKeyRef new_SecKeyCreateWithData(CFDataRef keyData, CFDictionaryRef parameters, CFErrorRef *error) {
    NSMutableDictionary *paramsCopy = ((__bridge NSDictionary *)parameters).mutableCopy;
    applyIsolation(paramsCopy, YES);
    SecKeyRef key = orig_SecKeyCreateWithData(keyData, (__bridge CFDictionaryRef)paramsCopy, error);
    if(!key && error && *error && useAccessGroup) {
        CFRelease(*error);
        *error = NULL;
        key = orig_SecKeyCreateWithData(keyData, parameters, error);
    }
    
    return key;
}

OSStatus new_SecKeyGeneratePair(CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey) {
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)parameters).mutableCopy;
    applyIsolation(queryCopy, YES);
    OSStatus status = orig_SecKeyGeneratePair((__bridge CFDictionaryRef)queryCopy, publicKey, privateKey);
    if(status == errSecParam && useAccessGroup) {
        return orig_SecKeyGeneratePair(parameters, publicKey, privateKey);
    }
    
    return status;
}

void SecItemGuestHooksInit(void)  {

    containerId = [NSString stringWithUTF8String:getenv("HOME")].lastPathComponent;
    NSDictionary* infoDict = [NSUserDefaults guestContainerInfo];
    int keychainGroupId = [infoDict[@"keychainGroupId"] intValue];
    if(!infoDict[@"keychainGroupId"] || keychainGroupId < 0) {
        // V94: 组缺失以前落到 0/-1，所有多开共用一组。
        // 按容器文件夹名稳定派生一组（宿主启动前也会修）。
        uint32_t hash = 2166136261u;
        for(NSUInteger i = 0; i < containerId.length; i++) {
            hash ^= [containerId characterAtIndex:i];
            hash *= 16777619u;
        }
        keychainGroupId = 1 + (int)(hash % 127);
    }
    NSString* groupId = [LCSharedUtils teamIdentifier];
    if(keychainGroupId == 0) {
        accessGroup = [NSString stringWithFormat:@"%@.com.kdt.livecontainer.shared", groupId];
    } else {
        accessGroup = [NSString stringWithFormat:@"%@.com.kdt.livecontainer.shared.%d", groupId, keychainGroupId];
    }
    
    // check if the keychain access group is available
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrAccount: @"NonExistentKey",
        (__bridge id)kSecAttrService: @"NonExistentService",
        (__bridge id)kSecAttrAccessGroup: accessGroup,
        (__bridge id)kSecReturnData: @NO
    };
    
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, NULL);
    if(status == errSecMissingEntitlement) {
        // V94: 不放弃钩子。没组权限就按容器命名空间隔离，
        // 多开不串号（旧共用条目读不到，各份重登一次）。
        NSLog(@"[LC] keychain access group %@ unavailable, namespace isolation for container %@", accessGroup, containerId);
        useAccessGroup = NO;
        namespaceItems = YES;
    }
    // V98: isolateAppGroup 容器（宿主对多开强制开）
    // 即使组权限在，也加容器命名空间双保险。
    if([infoDict[@"isolateAppGroup"] boolValue]) {
        namespaceItems = YES;
    }
    if(namespaceItems) {
        namespacePrefix = [NSString stringWithFormat:@"LCISO:%@:", containerId];
    }
    
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemAdd, new_SecItemAdd, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemCopyMatching, new_SecItemCopyMatching, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemUpdate, new_SecItemUpdate, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemDelete, new_SecItemDelete, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyCreateRandomKey, new_SecKeyCreateRandomKey, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyCreateWithData, new_SecKeyCreateWithData, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyGeneratePair, new_SecKeyGeneratePair, nil);
}
