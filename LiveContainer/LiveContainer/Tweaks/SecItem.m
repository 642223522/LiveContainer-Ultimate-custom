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
// V99: 命名空间恒开，不再依赖宿主侧多开检测
// （isolateAppGroup 标志/兄弟容器扫描一旦漏检，
// 以前就只靠访问组，组撞了直接串号；V98 真机
// 删了重装仍串）。每个容器条目都加容器前缀。
static BOOL namespaceItems = YES;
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

// V99: errSecParam 重试也必须隔离。以前回退原始
// query（无访问组、无命名空间），条目落进宿主
// 默认组共用区，是串号通道之一。现在重试只去
// 访问组，命名空间保留。
static NSMutableDictionary* isolatedNoGroup(CFDictionaryRef query, BOOL isKey) {
    NSMutableDictionary *copy = ((__bridge NSDictionary *)query).mutableCopy;
    BOOL saved = useAccessGroup;
    useAccessGroup = NO;
    applyIsolation(copy, isKey);
    useAccessGroup = saved;
    return copy;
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

// V99 覆盖升级保登录（收紧 V98）：命名空间条目
// 没找到时回退读旧条目，但必须验 alis 归属。
// V98 只把 alis 放进 query 就信了——alis 若不
// 是 generic password 的匹配属性，回退会读到
// 同组里别的分身的旧条目；钥匙串删软件不删，
// 删了重装的新分身也会把旧登录读回来串号。
// 现在强制带属性回来逐条验 alis==本容器，
// 验不过当没找到，各份重登一次也不串。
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

// 把带属性的旧条目结果还原成调用方要的形态。
// 返回 nil 表示归属验不过。
static id verifiedLegacyResult(id obj, NSDictionary* origQuery) {
    if([obj isKindOfClass:NSArray.class]) {
        NSMutableArray* out = [NSMutableArray array];
        for(id item in (NSArray*)obj) {
            id v = verifiedLegacyResult(item, origQuery);
            if(v) [out addObject:v];
        }
        return out.count ? out : nil;
    }
    if(![obj isKindOfClass:NSDictionary.class]) {
        return nil;
    }
    NSDictionary* dict = obj;
    if(![dict[@"alis"] isEqual:containerId]) {
        return nil;
    }
    BOOL wantAttrs = [origQuery[(__bridge id)kSecReturnAttributes] boolValue];
    BOOL wantData = [origQuery[(__bridge id)kSecReturnData] boolValue];
    BOOL wantRef = [origQuery[(__bridge id)kSecReturnRef] boolValue];
    BOOL wantPersistent = [origQuery[(__bridge id)kSecReturnPersistentRef] boolValue];
    if(wantAttrs || (!wantData && !wantRef && !wantPersistent)) {
        return dict;
    }
    if(wantData && dict[(__bridge id)kSecValueData]) {
        return dict[(__bridge id)kSecValueData];
    }
    if(wantRef && dict[(__bridge id)kSecValueRef]) {
        return dict[(__bridge id)kSecValueRef];
    }
    if(wantPersistent && dict[(__bridge id)kSecValuePersistentRef]) {
        return dict[(__bridge id)kSecValuePersistentRef];
    }
    return nil;
}

static OSStatus legacyCopyMatchingVerified(CFDictionaryRef query, CFTypeRef *result) {
    NSMutableDictionary *q = legacyQuery(query);
    q[(__bridge id)kSecReturnAttributes] = @YES;
    CFTypeRef raw = NULL;
    OSStatus status = orig_SecItemCopyMatching((__bridge CFDictionaryRef)q, &raw);
    if(status != errSecSuccess || !raw) {
        return status == errSecSuccess ? errSecItemNotFound : status;
    }
    id verified = verifiedLegacyResult((__bridge id)raw, (__bridge NSDictionary*)query);
    CFRelease(raw);
    if(!verified) {
        return errSecItemNotFound;
    }
    if(result) {
        *result = (__bridge_retained CFTypeRef)verified;
    }
    return errSecSuccess;
}

// V100: 无范围钥匙串查询隔离。以前命名空间只给
// service/account/server/label 加前缀；查询不带这些
// 属性时（只带 class 枚举全部、或只带 class+
// returnData 取第一条），前缀无处可加，alis 又不是
// 匹配属性，结果会把同组别的分身条目也返回，
// 登录就串。现在无范围查询强制带属性枚举、逐条
// 验 alis==本容器，只留自己那份再按原查询形态
// 返回；无范围删除/更新同样只动自己那份。
static BOOL isScopedQuery(NSDictionary* query) {
    for(id key in @[(__bridge id)kSecAttrService,
                    (__bridge id)kSecAttrAccount,
                    (__bridge id)kSecAttrServer,
                    (__bridge id)kSecAttrLabel,
                    (__bridge id)kSecAttrSecurityDomain,
                    (__bridge id)kSecAttrPath]) {
        if(query[key]) return YES;
    }
    return NO;
}

static id shapeResult(NSDictionary* dict, NSDictionary* origQuery) {
    BOOL wantAttrs = [origQuery[(__bridge id)kSecReturnAttributes] boolValue];
    BOOL wantData = [origQuery[(__bridge id)kSecReturnData] boolValue];
    BOOL wantRef = [origQuery[(__bridge id)kSecReturnRef] boolValue];
    BOOL wantPersistent = [origQuery[(__bridge id)kSecReturnPersistentRef] boolValue];
    if(wantAttrs || (!wantData && !wantRef && !wantPersistent)) {
        return stripNamespace(dict);
    }
    if(wantData && dict[(__bridge id)kSecValueData]) {
        return dict[(__bridge id)kSecValueData];
    }
    if(wantRef && dict[(__bridge id)kSecValueRef]) {
        return dict[(__bridge id)kSecValueRef];
    }
    if(wantPersistent && dict[(__bridge id)kSecValuePersistentRef]) {
        return dict[(__bridge id)kSecValuePersistentRef];
    }
    return nil;
}


// V102: 覆盖保登录。覆盖升级/换签名后钥匙串组号可能
// 变（组重分配、签名组权限变化），条目还在旧组里，
// 只查当前组就读不到、登录像丢了。当前组查不到时，
// 跨全部 shared 组 + 默认组找回本容器条目（命名空间
// 前缀 + alis 双验，只认自己那份，不串分身），找到
// 后迁一份进当前组，之后走正常路径。
static OSStatus crossGroupCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    NSString* team = [LCSharedUtils teamIdentifier];
    if(!team.length || !containerId.length) return errSecItemNotFound;
    NSMutableArray* groups = [NSMutableArray array];
    [groups addObject:[NSNull null]]; // 默认组（无组权限时期写的）
    for(int i = 0; i < 128; i++) {
        NSString* g = i == 0
            ? [NSString stringWithFormat:@"%@.com.kdt.livecontainer.shared", team]
            : [NSString stringWithFormat:@"%@.com.kdt.livecontainer.shared.%d", team, i];
        if(![g isEqualToString:accessGroup]) [groups addObject:g];
    }
    for(id g in groups) {
        for(NSNumber* legacy in @[@NO, @YES]) {
            NSMutableDictionary *q = ((__bridge NSDictionary*)query).mutableCopy;
            if(legacy.boolValue) {
                q[@"alis"] = containerId;
            } else {
                BOOL saved = useAccessGroup; useAccessGroup = NO;
                applyIsolation(q, NO); useAccessGroup = saved;
            }
            if([g isKindOfClass:NSString.class]) {
                q[(__bridge id)kSecAttrAccessGroup] = g;
            } else {
                [q removeObjectForKey:(__bridge id)kSecAttrAccessGroup];
            }
            q[(__bridge id)kSecReturnAttributes] = @YES;
            q[(__bridge id)kSecReturnData] = @YES;
            q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitAll;
            CFTypeRef raw = NULL;
            OSStatus st = orig_SecItemCopyMatching((__bridge CFDictionaryRef)q, &raw);
            if(st != errSecSuccess || !raw) continue;
            id items = (__bridge_transfer id)raw;
            if(![items isKindOfClass:NSArray.class]) items = @[items];
            for(NSDictionary* item in items) {
                if(![item isKindOfClass:NSDictionary.class]) continue;
                if(![item[@"alis"] isEqual:containerId]) continue;
                // 迁一份进当前组（命名空间形态）
                if(item[(__bridge id)kSecValueData]) {
                    NSMutableDictionary* add = [NSMutableDictionary dictionary];
                    for(id k in @[(__bridge id)kSecClass,
                                  (__bridge id)kSecAttrService,
                                  (__bridge id)kSecAttrAccount,
                                  (__bridge id)kSecAttrServer,
                                  (__bridge id)kSecAttrLabel]) {
                        if(item[k]) add[k] = item[k];
                    }
                    if(!add[(__bridge id)kSecClass]) {
                        add[(__bridge id)kSecClass] =
                            ((__bridge NSDictionary*)query)[(__bridge id)kSecClass];
                    }
                    // 旧无前缀条目迁入时补命名空间
                    if(legacy.boolValue) {
                        BOOL saved = useAccessGroup; useAccessGroup = NO;
                        applyIsolation(add, NO); useAccessGroup = saved;
                    }
                    if(useAccessGroup) {
                        add[(__bridge id)kSecAttrAccessGroup] = accessGroup;
                    }
                    add[@"alis"] = containerId;
                    add[(__bridge id)kSecValueData] = item[(__bridge id)kSecValueData];
                    orig_SecItemAdd((__bridge CFDictionaryRef)add, NULL);
                }
                id shaped = shapeResult(item, (__bridge NSDictionary*)query);
                if(!shaped) continue;
                NSLog(@"[LC] V102 keychain item recovered from group %@ legacy=%d", g, legacy.boolValue);
                if(result) *result = (__bridge_retained CFTypeRef)shaped;
                return errSecSuccess;
            }
        }
    }
    return errSecItemNotFound;
}

// 枚举本容器自己的条目（带属性）。legacy=YES 时查
// 无前缀旧条目，同样逐条验 alis。
static NSArray* probeOwnItems(CFDictionaryRef query, BOOL legacy) {
    NSMutableDictionary *q = ((__bridge NSDictionary *)query).mutableCopy;
    if(legacy) {
        q = legacyQuery(query);
    } else {
        applyIsolation(q, NO);
    }
    q[(__bridge id)kSecReturnAttributes] = @YES;
    q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitAll;
    CFTypeRef raw = NULL;
    OSStatus status = orig_SecItemCopyMatching((__bridge CFDictionaryRef)q, &raw);
    if(status == errSecParam && useAccessGroup && !legacy) {
        NSMutableDictionary *retry = isolatedNoGroup(query, NO);
        retry[(__bridge id)kSecReturnAttributes] = @YES;
        retry[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitAll;
        status = orig_SecItemCopyMatching((__bridge CFDictionaryRef)retry, &raw);
    }
    if(status != errSecSuccess || !raw) {
        return @[];
    }
    id items = (__bridge_transfer id)raw;
    if(![items isKindOfClass:NSArray.class]) items = @[items];
    NSMutableArray* own = [NSMutableArray array];
    for(id item in (NSArray*)items) {
        if([item isKindOfClass:NSDictionary.class] &&
           [item[@"alis"] isEqual:containerId]) {
            [own addObject:item];
        }
    }
    return own;
}

static NSMutableDictionary* exactItemQuery(NSDictionary* item,
                                          NSDictionary* origQuery) {
    NSMutableDictionary *q = [NSMutableDictionary dictionary];
    for(id k in @[(__bridge id)kSecClass,
                  (__bridge id)kSecAttrService,
                  (__bridge id)kSecAttrAccount,
                  (__bridge id)kSecAttrServer,
                  (__bridge id)kSecAttrLabel,
                  (__bridge id)kSecAttrAccessGroup]) {
        if(item[k]) q[k] = item[k];
    }
    if(!q[(__bridge id)kSecClass] && origQuery[(__bridge id)kSecClass]) {
        q[(__bridge id)kSecClass] = origQuery[(__bridge id)kSecClass];
    }
    q[@"alis"] = containerId;
    return q;
}

OSStatus new_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    NSMutableDictionary *attributesCopy = ((__bridge NSDictionary *)attributes).mutableCopy;
    applyIsolation(attributesCopy, NO);
    // for keychain deletion in LCUI
    attributesCopy[@"alis"] = containerId;

    OSStatus status = orig_SecItemAdd((__bridge CFDictionaryRef)attributesCopy, result);
    if(status == errSecParam && useAccessGroup) {
        NSMutableDictionary *retry = isolatedNoGroup(attributes, NO);
        retry[@"alis"] = containerId;
        return orig_SecItemAdd((__bridge CFDictionaryRef)retry, result);
    }
    
    return status;
}

OSStatus new_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    if(namespaceItems && !isScopedQuery((__bridge NSDictionary*)query)) {
        // V100: 无范围查询只返回本容器条目。
        NSArray* own = probeOwnItems(query, NO);
        if(own.count == 0) {
            own = probeOwnItems(query, YES);
        }
        if(own.count == 0) {
            return errSecItemNotFound;
        }
        NSDictionary* origQuery = (__bridge NSDictionary*)query;
        BOOL wantAll = [origQuery[(__bridge id)kSecMatchLimit]
            isEqual:(__bridge id)kSecMatchLimitAll];
        NSMutableArray* shaped = [NSMutableArray array];
        for(NSDictionary* item in own) {
            id v = shapeResult(item, origQuery);
            if(v) [shaped addObject:v];
            if(!wantAll && shaped.count) break;
        }
        if(shaped.count == 0) {
            return errSecItemNotFound;
        }
        if(result) {
            *result = (__bridge_retained CFTypeRef)
                (wantAll ? (id)shaped : shaped.firstObject);
        }
        return errSecSuccess;
    }
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)query).mutableCopy;
    applyIsolation(queryCopy, NO);
    OSStatus status = orig_SecItemCopyMatching((__bridge CFDictionaryRef)queryCopy, result);
    if(status == errSecParam && useAccessGroup) {
        // V99: 不支持访问组的搜索也只去组、保留命名空间，
        // 不再回退原始 query 进共用区。
        status = orig_SecItemCopyMatching((__bridge CFDictionaryRef)isolatedNoGroup(query, NO), result);
    }
    if(status == errSecItemNotFound && namespaceItems) {
        OSStatus legacy = legacyCopyMatchingVerified(query, result);
        if(legacy == errSecSuccess) return legacy;
        // V102: 当前组没有就跨组找回（覆盖保登录）
        return crossGroupCopyMatching(query, result);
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
    if(namespaceItems && !isScopedQuery((__bridge NSDictionary*)query)) {
        // V100: 无范围更新只改本容器条目。
        NSArray* own = probeOwnItems(query, NO);
        if(own.count == 0) {
            return errSecItemNotFound;
        }
        NSMutableDictionary *attrCopy =
            ((__bridge NSDictionary *)attributesToUpdate).mutableCopy;
        applyIsolation(attrCopy, NO);
        OSStatus last = errSecItemNotFound;
        for(NSDictionary* item in own) {
            last = orig_SecItemUpdate(
                (__bridge CFDictionaryRef)exactItemQuery(item,
                    (__bridge NSDictionary*)query),
                (__bridge CFDictionaryRef)attrCopy);
        }
        return last;
    }
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)query).mutableCopy;
    applyIsolation(queryCopy, NO);

    NSMutableDictionary *attrCopy = ((__bridge NSDictionary *)attributesToUpdate).mutableCopy;
    applyIsolation(attrCopy, NO);

    OSStatus status = orig_SecItemUpdate((__bridge CFDictionaryRef)queryCopy, (__bridge CFDictionaryRef)attrCopy);

    if(status == errSecItemNotFound && namespaceItems) {
        // V99: 不再直接更新旧条目（alis 匹配不可信时
        // 会改到别的分身）。把 query+更新属性合并成
        // 命名空间新条目 Add，旧条目留着只读迁移。
        NSMutableDictionary *addAttrs = ((__bridge NSDictionary *)query).mutableCopy;
        [addAttrs addEntriesFromDictionary:(__bridge NSDictionary *)attributesToUpdate];
        for(id k in @[(__bridge id)kSecReturnData,
                      (__bridge id)kSecReturnAttributes,
                      (__bridge id)kSecReturnRef,
                      (__bridge id)kSecReturnPersistentRef,
                      (__bridge id)kSecMatchLimit,
                      (__bridge id)kSecMatchCaseInsensitive]) {
            [addAttrs removeObjectForKey:k];
        }
        applyIsolation(addAttrs, NO);
        addAttrs[@"alis"] = containerId;
        OSStatus addStatus = orig_SecItemAdd((__bridge CFDictionaryRef)addAttrs, NULL);
        if(addStatus == errSecDuplicateItem) {
            return orig_SecItemUpdate((__bridge CFDictionaryRef)queryCopy,
                                      (__bridge CFDictionaryRef)attrCopy);
        }
        return addStatus;
    }
    if(status == errSecParam && useAccessGroup) {
        return orig_SecItemUpdate((__bridge CFDictionaryRef)isolatedNoGroup(query, NO),
                                  (__bridge CFDictionaryRef)isolatedNoGroup(attributesToUpdate, NO));
    }
    
    return status;
}

OSStatus new_SecItemDelete(CFDictionaryRef query){
    if(namespaceItems && !isScopedQuery((__bridge NSDictionary*)query)) {
        // V100: 无范围删除（登出清全部）只删本容器
        // 条目，含旧条目，不误删别的分身。
        BOOL deleted = NO;
        for(NSNumber* legacy in @[@NO, @YES]) {
            for(NSDictionary* item in probeOwnItems(query, legacy.boolValue)) {
                if(orig_SecItemDelete((__bridge CFDictionaryRef)
                    exactItemQuery(item, (__bridge NSDictionary*)query))
                    == errSecSuccess) {
                    deleted = YES;
                }
            }
        }
        return deleted ? errSecSuccess : errSecItemNotFound;
    }
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)query).mutableCopy;
    applyIsolation(queryCopy, NO);
    OSStatus status = orig_SecItemDelete((__bridge CFDictionaryRef)queryCopy);
    BOOL legacyDeleted = NO;
    if(namespaceItems) {
        // V99: 登出也要删自己那份旧条目，不然回退
        // 读取会把登录复活。但先验 alis 归属、按
        // 验过的精确属性删，不盲删。
        NSMutableDictionary *probe = legacyQuery(query);
        probe[(__bridge id)kSecReturnAttributes] = @YES;
        probe[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitAll;
        CFTypeRef raw = NULL;
        if(orig_SecItemCopyMatching((__bridge CFDictionaryRef)probe, &raw) == errSecSuccess && raw) {
            id items = (__bridge id)raw;
            if(![items isKindOfClass:NSArray.class]) items = @[items];
            for(id item in (NSArray*)items) {
                if(![item isKindOfClass:NSDictionary.class]) continue;
                if(![item[@"alis"] isEqual:containerId]) continue;
                NSMutableDictionary *del = [NSMutableDictionary dictionary];
                for(id k in @[(__bridge id)kSecClass,
                              (__bridge id)kSecAttrService,
                              (__bridge id)kSecAttrAccount,
                              (__bridge id)kSecAttrServer,
                              (__bridge id)kSecAttrAccessGroup]) {
                    if(item[k]) del[k] = item[k];
                }
                if(!del[(__bridge id)kSecClass]) {
                    del[(__bridge id)kSecClass] =
                        ((__bridge NSDictionary*)query)[(__bridge id)kSecClass];
                }
                del[@"alis"] = containerId;
                if(orig_SecItemDelete((__bridge CFDictionaryRef)del) == errSecSuccess) {
                    legacyDeleted = YES;
                }
            }
            CFRelease(raw);
        }
        if(status == errSecSuccess || legacyDeleted) {
            return errSecSuccess;
        }
    }
    if(status == errSecParam && useAccessGroup) {
        return orig_SecItemDelete((__bridge CFDictionaryRef)isolatedNoGroup(query, NO));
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
        key = orig_SecKeyCreateRandomKey((__bridge CFDictionaryRef)isolatedNoGroup(parameters, YES), error);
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
        key = orig_SecKeyCreateWithData(keyData, (__bridge CFDictionaryRef)isolatedNoGroup(parameters, YES), error);
    }
    
    return key;
}

OSStatus new_SecKeyGeneratePair(CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey) {
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)parameters).mutableCopy;
    applyIsolation(queryCopy, YES);
    OSStatus status = orig_SecKeyGeneratePair((__bridge CFDictionaryRef)queryCopy, publicKey, privateKey);
    if(status == errSecParam && useAccessGroup) {
        return orig_SecKeyGeneratePair((__bridge CFDictionaryRef)isolatedNoGroup(parameters, YES), publicKey, privateKey);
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
    // V99: 命名空间恒开（见文件头），不依赖
    // isolateAppGroup 标志是否被宿主写上。
    namespaceItems = YES;
    namespacePrefix = [NSString stringWithFormat:@"LCISO:%@:", containerId];
    NSLog(@"[LC] isolation container=%@ group=%@ useAccessGroup=%d isolateAppGroup=%d",
          containerId, accessGroup, useAccessGroup,
          [infoDict[@"isolateAppGroup"] boolValue]);
    
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemAdd, new_SecItemAdd, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemCopyMatching, new_SecItemCopyMatching, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemUpdate, new_SecItemUpdate, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemDelete, new_SecItemDelete, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyCreateRandomKey, new_SecKeyCreateRandomKey, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyCreateWithData, new_SecKeyCreateWithData, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyGeneratePair, new_SecKeyGeneratePair, nil);
}
