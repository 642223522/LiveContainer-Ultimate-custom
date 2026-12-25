#import <Foundation/Foundation.h>

extern int extract(NSString* fileToExtract, NSString* extractionPath, NSProgress* progress);

// V23: decompress a raw compressed stream (Packages.gz/.bz2/.xz/.zst)
// via libarchive filter_all + raw format. Returns nil on failure.
NSData* _Nullable LCDecompressData(NSData* _Nonnull data);
