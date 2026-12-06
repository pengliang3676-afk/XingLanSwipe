#import "XLSettingsOverlayView.h"
#import "XingLanSwipeShared.h"

typedef NS_ENUM(NSInteger, XLFieldIndex) {
    XLFieldSwipeMin = 0,
    XLFieldSwipeMax = 1,
    XLFieldBackMin = 2,
    XLFieldBackMax = 3,
    XLFieldNovelMin = 4,
    XLFieldNovelMax = 5,
    XLFieldCount = 6
};

static uint32_t XLClampDelay(uint32_t value) {
    if (value < XLMinAllowedDelay) return XLMinAllowedDelay;
    if (value > XLMaxAllowedDelay) return XLMaxAllowedDelay;
    return value;
}

static void XLNormalizePair(uint32_t *minValue, uint32_t *maxValue,
                            uint32_t defaultMin, uint32_t defaultMax) {
    uint32_t lo = (*minValue > 0) ? XLClampDelay(*minValue) : defaultMin;
    uint32_t hi = (*maxValue > 0) ? XLClampDelay(*maxValue) : defaultMax;
    if (lo > hi) {
        uint32_t tmp = lo;
        lo = hi;
        hi = tmp;
    }
    *minValue = lo;
    *maxValue = hi;
}

@implementation XLSettingsOverlayView {
    XLSettingsSaveBlock _onSave;
    XLSettingsCancelBlock _onCancel;
    NSMutableArray<UIButton *> *_fieldButtons;
    NSMutableArray<NSString *> *_fieldValues;
    NSInteger _activeIndex;
    BOOL _replaceOnNextDigit;
}

- (instancetype)initWithConfig:(XLTimingConfig)config
                        onSave:(XLSettingsSaveBlock)onSave
                      onCancel:(XLSettingsCancelBlock)onCancel {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    _onSave = [onSave copy];
    _onCancel = [onCancel copy];
    _fieldButtons = [NSMutableArray arrayWithCapacity:XLFieldCount];
    _fieldValues = [NSMutableArray arrayWithCapacity:XLFieldCount];
    _activeIndex = XLFieldSwipeMin;
    _replaceOnNextDigit = YES;

    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    self.userInteractionEnabled = YES;

    [self buildCardUI];
    [self loadConfig:config];
    return self;
}

- (void)buildCardUI {
    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithRed:0.11 green:0.11 blue:0.13 alpha:0.97];
    card.layer.cornerRadius = 18.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    card.layer.shadowColor = UIColor.blackColor.CGColor;
    card.layer.shadowOpacity = 0.45;
    card.layer.shadowRadius = 14.0;
    card.layer.shadowOffset = CGSizeMake(0.0, 6.0);
    [self addSubview:card];

    UILabel *titleLabel = [UILabel new];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = @"时间设置（秒）";
    titleLabel.textColor = UIColor.whiteColor;
    titleLabel.font = [UIFont boldSystemFontOfSize:17.0];
    titleLabel.textAlignment = NSTextAlignmentCenter;
    [card addSubview:titleLabel];

    UIStackView *rowsStack = [UIStackView new];
    rowsStack.translatesAutoresizingMaskIntoConstraints = NO;
    rowsStack.axis = UILayoutConstraintAxisVertical;
    rowsStack.spacing = 8.0;
    [card addSubview:rowsStack];

    NSArray<NSString *> *rowTitles = @[@"视频上滑", @"返回识别", @"小说翻页"];
    for (NSInteger row = 0; row < 3; row++) {
        UIView *rowView = [self makeTimingRowWithTitle:rowTitles[(NSUInteger)row]
                                              minIndex:row * 2
                                              maxIndex:row * 2 + 1];
        [rowsStack addArrangedSubview:rowView];
    }

    UILabel *hintLabel = [UILabel new];
    hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    hintLabel.text = @"范围 1–9999 秒，最小与最大相同即为固定间隔";
    hintLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    hintLabel.font = [UIFont systemFontOfSize:12.0];
    hintLabel.textAlignment = NSTextAlignmentCenter;
    [card addSubview:hintLabel];

    UIStackView *keypadStack = [self makeKeypadStack];
    [card addSubview:keypadStack];

    UIButton *cancelButton = [UIButton buttonWithType:UIButtonTypeCustom];
    cancelButton.translatesAutoresizingMaskIntoConstraints = NO;
    [cancelButton setTitle:@"取消" forState:UIControlStateNormal];
    [cancelButton setTitleColor:[UIColor colorWithWhite:0.90 alpha:1.0]
                       forState:UIControlStateNormal];
    cancelButton.titleLabel.font = [UIFont boldSystemFontOfSize:16.0];
    cancelButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    cancelButton.layer.cornerRadius = 11.0;
    [cancelButton addTarget:self
                     action:@selector(cancelTapped)
           forControlEvents:UIControlEventTouchUpInside];

    UIButton *saveButton = [UIButton buttonWithType:UIButtonTypeCustom];
    saveButton.translatesAutoresizingMaskIntoConstraints = NO;
    [saveButton setTitle:@"保存生效" forState:UIControlStateNormal];
    [saveButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    saveButton.titleLabel.font = [UIFont boldSystemFontOfSize:16.0];
    saveButton.backgroundColor = [UIColor colorWithRed:0.15 green:0.68 blue:0.38 alpha:1.0];
    saveButton.layer.cornerRadius = 11.0;
    [saveButton addTarget:self
                   action:@selector(saveTapped)
         forControlEvents:UIControlEventTouchUpInside];

    UIStackView *actionsStack = [[UIStackView alloc] initWithArrangedSubviews:@[
        cancelButton, saveButton
    ]];
    actionsStack.translatesAutoresizingMaskIntoConstraints = NO;
    actionsStack.axis = UILayoutConstraintAxisHorizontal;
    actionsStack.distribution = UIStackViewDistributionFillEqually;
    actionsStack.spacing = 10.0;
    [card addSubview:actionsStack];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:316.0],

        [titleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [titleLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:16.0],

        [rowsStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [rowsStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [rowsStack.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:14.0],

        [hintLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [hintLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [hintLabel.topAnchor constraintEqualToAnchor:rowsStack.bottomAnchor constant:8.0],

        [keypadStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [keypadStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [keypadStack.topAnchor constraintEqualToAnchor:hintLabel.bottomAnchor constant:10.0],

        [actionsStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [actionsStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [actionsStack.topAnchor constraintEqualToAnchor:keypadStack.bottomAnchor constant:12.0],
        [actionsStack.heightAnchor constraintEqualToConstant:44.0],
        [actionsStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
    ]];
}

- (UIView *)makeTimingRowWithTitle:(NSString *)title
                          minIndex:(NSInteger)minIndex
                          maxIndex:(NSInteger)maxIndex {
    UIView *row = [UIView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *label = [UILabel new];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = title;
    label.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];
    label.font = [UIFont boldSystemFontOfSize:15.0];

    UIButton *minButton = [self makeFieldButtonWithTag:minIndex];
    UIButton *maxButton = [self makeFieldButtonWithTag:maxIndex];
    [_fieldButtons addObject:minButton];
    [_fieldButtons addObject:maxButton];

    UILabel *dash = [UILabel new];
    dash.translatesAutoresizingMaskIntoConstraints = NO;
    dash.text = @"–";
    dash.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
    dash.font = [UIFont boldSystemFontOfSize:16.0];
    dash.textAlignment = NSTextAlignmentCenter;

    [row addSubview:label];
    [row addSubview:minButton];
    [row addSubview:dash];
    [row addSubview:maxButton];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:38.0],
        [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [label.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [label.widthAnchor constraintEqualToConstant:82.0],

        [minButton.leadingAnchor constraintEqualToAnchor:label.trailingAnchor constant:6.0],
        [minButton.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [minButton.heightAnchor constraintEqualToConstant:36.0],

        [dash.leadingAnchor constraintEqualToAnchor:minButton.trailingAnchor constant:4.0],
        [dash.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [dash.widthAnchor constraintEqualToConstant:16.0],

        [maxButton.leadingAnchor constraintEqualToAnchor:dash.trailingAnchor constant:4.0],
        [maxButton.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [maxButton.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [maxButton.heightAnchor constraintEqualToConstant:36.0],
        [maxButton.widthAnchor constraintEqualToAnchor:minButton.widthAnchor],
    ]];
    return row;
}

- (UIButton *)makeFieldButtonWithTag:(NSInteger)tag {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.tag = tag;
    button.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:16.0
                                                              weight:UIFontWeightBold];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.layer.cornerRadius = 8.0;
    button.layer.borderWidth = 1.0;
    [button addTarget:self
               action:@selector(fieldTapped:)
     forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIStackView *)makeKeypadStack {
    UIStackView *grid = [UIStackView new];
    grid.translatesAutoresizingMaskIntoConstraints = NO;
    grid.axis = UILayoutConstraintAxisVertical;
    grid.spacing = 6.0;

    NSArray<NSArray<NSString *> *> *rows = @[
        @[@"1", @"2", @"3"],
        @[@"4", @"5", @"6"],
        @[@"7", @"8", @"9"],
        @[@"清空", @"0", @"⌫"],
    ];

    for (NSArray<NSString *> *titles in rows) {
        UIStackView *rowStack = [UIStackView new];
        rowStack.axis = UILayoutConstraintAxisHorizontal;
        rowStack.distribution = UIStackViewDistributionFillEqually;
        rowStack.spacing = 6.0;

        for (NSString *keyTitle in titles) {
            UIButton *key = [UIButton buttonWithType:UIButtonTypeCustom];
            key.translatesAutoresizingMaskIntoConstraints = NO;
            [key setTitle:keyTitle forState:UIControlStateNormal];
            key.layer.cornerRadius = 9.0;
            [key.heightAnchor constraintEqualToConstant:40.0].active = YES;

            if ([keyTitle isEqualToString:@"清空"]) {
                key.tag = -2;
                key.titleLabel.font = [UIFont boldSystemFontOfSize:14.0];
                [key setTitleColor:[UIColor colorWithRed:1.0 green:0.70 blue:0.72 alpha:1.0]
                          forState:UIControlStateNormal];
                key.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
            } else if ([keyTitle isEqualToString:@"⌫"]) {
                key.tag = -1;
                key.titleLabel.font = [UIFont boldSystemFontOfSize:17.0];
                [key setTitleColor:[UIColor colorWithRed:1.0 green:0.80 blue:0.42 alpha:1.0]
                          forState:UIControlStateNormal];
                key.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
            } else {
                key.tag = keyTitle.integerValue;
                key.titleLabel.font = [UIFont boldSystemFontOfSize:19.0];
                [key setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
                key.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
            }

            [key addTarget:self
                    action:@selector(keypadTapped:)
          forControlEvents:UIControlEventTouchUpInside];
            [rowStack addArrangedSubview:key];
        }
        [grid addArrangedSubview:rowStack];
    }
    return grid;
}

- (void)loadConfig:(XLTimingConfig)config {
    [_fieldValues removeAllObjects];
    [_fieldValues addObject:[NSString stringWithFormat:@"%u", config.swipeMin]];
    [_fieldValues addObject:[NSString stringWithFormat:@"%u", config.swipeMax]];
    [_fieldValues addObject:[NSString stringWithFormat:@"%u", config.backMin]];
    [_fieldValues addObject:[NSString stringWithFormat:@"%u", config.backMax]];
    [_fieldValues addObject:[NSString stringWithFormat:@"%u", config.novelMin]];
    [_fieldValues addObject:[NSString stringWithFormat:@"%u", config.novelMax]];
    _activeIndex = XLFieldSwipeMin;
    _replaceOnNextDigit = YES;
    [self refreshFields];
}

- (void)refreshFields {
    UIColor *activeBorder = [UIColor colorWithRed:0.30 green:0.65 blue:1.0 alpha:1.0];
    UIColor *activeFill = [UIColor colorWithRed:0.30 green:0.65 blue:1.0 alpha:0.18];
    UIColor *idleBorder = [UIColor colorWithWhite:1.0 alpha:0.18];
    UIColor *idleFill = [UIColor colorWithWhite:1.0 alpha:0.07];

    for (NSInteger i = 0; i < XLFieldCount; i++) {
        UIButton *button = _fieldButtons[(NSUInteger)i];
        NSString *text = _fieldValues[(NSUInteger)i];
        [button setTitle:(text.length > 0 ? text : @"—") forState:UIControlStateNormal];
        [button setTitleColor:(text.length > 0 ? UIColor.whiteColor
                                               : [UIColor colorWithWhite:0.45 alpha:1.0])
                     forState:UIControlStateNormal];
        BOOL active = (i == _activeIndex);
        button.backgroundColor = active ? activeFill : idleFill;
        button.layer.borderColor = (active ? activeBorder : idleBorder).CGColor;
        button.layer.borderWidth = active ? 2.0 : 1.0;
    }
}

- (void)fieldTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= XLFieldCount) return;
    _activeIndex = sender.tag;
    _replaceOnNextDigit = YES;
    [self refreshFields];
}

- (void)keypadTapped:(UIButton *)sender {
    if (_activeIndex < 0 || _activeIndex >= XLFieldCount) return;
    NSString *current = _fieldValues[(NSUInteger)_activeIndex];

    if (sender.tag == -2) {
        // Clear field
        _fieldValues[(NSUInteger)_activeIndex] = @"";
        _replaceOnNextDigit = NO;
    } else if (sender.tag == -1) {
        // Backspace
        if (current.length > 0) {
            _fieldValues[(NSUInteger)_activeIndex] =
                [current substringToIndex:current.length - 1];
        }
        _replaceOnNextDigit = NO;
    } else if (sender.tag >= 0 && sender.tag <= 9) {
        NSString *digit = [NSString stringWithFormat:@"%ld", (long)sender.tag];
        NSString *updated;
        if (_replaceOnNextDigit || current.length == 0 || [current isEqualToString:@"0"]) {
            updated = digit;
            _replaceOnNextDigit = NO;
        } else if (current.length < 4) {
            updated = [current stringByAppendingString:digit];
        } else {
            updated = current;
        }
        _fieldValues[(NSUInteger)_activeIndex] = updated;
    }
    [self refreshFields];
}

- (void)cancelTapped {
    if (_onCancel) _onCancel();
}

- (uint32_t)parsedValueAtIndex:(NSInteger)index {
    NSString *text = _fieldValues[(NSUInteger)index];
    if (text.length == 0) return 0;
    long long parsed = text.longLongValue;
    if (parsed <= 0) return 0;
    if (parsed > XLMaxAllowedDelay) return XLMaxAllowedDelay;
    return (uint32_t)parsed;
}

- (void)saveTapped {
    XLTimingConfig config = {
        .swipeMin = [self parsedValueAtIndex:XLFieldSwipeMin],
        .swipeMax = [self parsedValueAtIndex:XLFieldSwipeMax],
        .backMin = [self parsedValueAtIndex:XLFieldBackMin],
        .backMax = [self parsedValueAtIndex:XLFieldBackMax],
        .novelMin = [self parsedValueAtIndex:XLFieldNovelMin],
        .novelMax = [self parsedValueAtIndex:XLFieldNovelMax],
    };
    XLNormalizePair(&config.swipeMin, &config.swipeMax,
                    XLDefaultSwipeMinDelay, XLDefaultSwipeMaxDelay);
    XLNormalizePair(&config.backMin, &config.backMax,
                    XLDefaultBackMinDelay, XLDefaultBackMaxDelay);
    XLNormalizePair(&config.novelMin, &config.novelMax,
                    XLDefaultNovelMinDelay, XLDefaultNovelMaxDelay);
    if (_onSave) _onSave(config);
}

@end
