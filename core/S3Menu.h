//
//  S3Menu.h — 三指双击呼出的调试/控制面板
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface S3Menu : NSObject
+ (instancetype)shared;
- (void)toggle;
- (void)present;
@property (nonatomic, readonly, getter=isPresented) BOOL presented;
- (void)dismiss;
@end
