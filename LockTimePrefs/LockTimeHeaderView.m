//
//  LockTimeHeaderView.m
//

#import "LockTimeHeaderView.h"
#import "LockTimeTheme.h"

@interface LockTimeHeaderView ()
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *versionLabel;
@property (nonatomic, strong) UILabel *sloganLabel;
@property (nonatomic, strong) UILabel *featureLabel;
@end

@implementation LockTimeHeaderView

+ (CGFloat)lt_preferredHeight {
    return 112.0;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.clipsToBounds = NO;

        _cardView = [[UIView alloc] init];
        _cardView.layer.cornerRadius = 16.0;
        _cardView.layer.masksToBounds = YES;
        _cardView.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection *trait) {
            return trait.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor colorWithRed:0.110 green:0.137 blue:0.180 alpha:1.0]
                : [UIColor colorWithRed:0.933 green:0.953 blue:0.976 alpha:1.0];
        }];
        [self addSubview:_cardView];

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 13.0;
        _iconView.layer.masksToBounds = YES;
        _iconView.layer.borderWidth = 1.0;
        _iconView.layer.borderColor = [LTThemeColor() colorWithAlphaComponent:0.25].CGColor;
        _iconView.image = LTAppIcon();
        [_cardView addSubview:_iconView];

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.text = @"锁屏时间";
        _nameLabel.font = [UIFont systemFontOfSize:19.0 weight:UIFontWeightBold];
        _nameLabel.textColor = [UIColor labelColor];
        [_cardView addSubview:_nameLabel];

        _versionLabel = [[UILabel alloc] init];
        _versionLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
        _versionLabel.textColor = LTThemeColor();
        _versionLabel.textAlignment = NSTextAlignmentCenter;
        _versionLabel.backgroundColor = LTThemeTintBackground();
        _versionLabel.layer.cornerRadius = 9.0;
        _versionLabel.layer.masksToBounds = YES;
        _versionLabel.text = [self lt_versionText];
        [_cardView addSubview:_versionLabel];

        _sloganLabel = [[UILabel alloc] init];
        _sloganLabel.text = @"锁屏大时间 · 日期星期 · 农历";
        _sloganLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
        _sloganLabel.textColor = [UIColor secondaryLabelColor];
        _sloganLabel.numberOfLines = 1;
        _sloganLabel.adjustsFontSizeToFitWidth = YES;
        _sloganLabel.minimumScaleFactor = 0.8;
        [_cardView addSubview:_sloganLabel];

        _featureLabel = [[UILabel alloc] init];
        _featureLabel.text = @"大封面紧凑横排 · 字体库统一管理";
        _featureLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
        _featureLabel.textColor = [UIColor tertiaryLabelColor];
        _featureLabel.numberOfLines = 1;
        _featureLabel.adjustsFontSizeToFitWidth = YES;
        _featureLabel.minimumScaleFactor = 0.8;
        [_cardView addSubview:_featureLabel];
    }
    return self;
}

- (NSString *)lt_versionText {
    NSString *v = [[NSBundle bundleForClass:[self class]]
        objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (v.length == 0) v = @"1.2.0";
    return [NSString stringWithFormat:@"v%@", v];
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);
    CGFloat cardX = 16.0;
    CGFloat cardY = 10.0;
    CGFloat cardW = MAX(0.0, w - cardX * 2.0);
    CGFloat cardH = h - cardY * 2.0;
    self.cardView.frame = CGRectMake(cardX, cardY, cardW, cardH);

    CGFloat iconSize = 54.0;
    CGFloat iconX = 16.0;
    CGFloat iconY = (cardH - iconSize) / 2.0;
    self.iconView.frame = CGRectMake(iconX, iconY, iconSize, iconSize);

    CGFloat textX = iconX + iconSize + 14.0;
    CGFloat textW = MAX(0.0, cardW - textX - 14.0);

    // 名称 + 版本胶囊（同一行）。
    CGFloat nameH = 24.0;
    CGFloat nameY = 13.0;
    CGSize nameSize = [self.nameLabel sizeThatFits:CGSizeMake(textW, nameH)];
    self.nameLabel.frame = CGRectMake(textX, nameY, MIN(nameSize.width, textW), nameH);

    CGFloat badgeH = 17.0;
    CGFloat badgeW = [self.versionLabel sizeThatFits:CGSizeMake(180.0, badgeH)].width + 14.0;
    CGFloat badgeX = CGRectGetMaxX(self.nameLabel.frame) + 8.0;
    CGFloat badgeY = nameY + (nameH - badgeH) / 2.0;
    self.versionLabel.frame = CGRectMake(badgeX, badgeY, badgeW, badgeH);

    // 两行简介。
    self.sloganLabel.frame = CGRectMake(textX, 41.0, textW, 16.0);
    self.featureLabel.frame = CGRectMake(textX, 61.0, textW, 16.0);
}

@end
