import 'dart:ui' show Tristate;

import 'package:field_service/app/router/app_routes.dart';
import 'package:field_service/core/localization/app_localizations.dart';
import 'package:field_service/core/localization/locale_cubit.dart';
import 'package:field_service/core/theme/app_dimensions.dart';
import 'package:field_service/core/theme/app_spacing.dart';
import 'package:field_service/core/theme/app_theme.dart';
import 'package:field_service/core/widgets/language_switcher.dart';
import 'package:field_service/features/authentication/presentation/widgets/auth_scaffold.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/app_test_harness.dart';
import '../../support/test_authentication_repository.dart';

/// FU-3: the language switcher in the authentication top bar must fit small
/// phones at the largest Android font size.
///
/// The auth top bar is a fixed 48 dp row: the back action (or a placeholder)
/// plus the switcher. At 2.0x text on a 320 dp screen the switcher used to
/// overflow the row. These tests pin the fix: the switcher shrinks just
/// enough to fit, and only when it has to.
///
/// The text uses the hermetic test font, whose glyphs are wider than
/// Roboto's, so passing here is a stricter bar than a real device.

const double _topBarSidePadding = AppSpacing.md;

void main() {
  /// Pumps the shared auth shell exactly as the auth pages use it, with the
  /// real theme, localization delegates and [LocaleCubit].
  Future<LocaleCubit> pumpAuthShell(
    WidgetTester tester, {
    required double width,
    required double textScale,
    required Locale locale,
    bool withBackAction = false,
    TextDirection? forceDirection,
  }) async {
    tester.view.physicalSize = Size(width, 640);
    tester.view.devicePixelRatio = 1;
    // Same path as the Android "Font size" setting: platform -> MediaQuery.
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final LocaleCubit cubit = LocaleCubit(initialLocale: locale);
    addTearDown(cubit.close);

    await tester.pumpWidget(
      BlocProvider<LocaleCubit>.value(
        value: cubit,
        child: BlocBuilder<LocaleCubit, Locale>(
          builder: (BuildContext context, Locale active) => MaterialApp(
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: active,
            builder: forceDirection == null
                ? null
                : (BuildContext context, Widget? child) => Directionality(
                    textDirection: forceDirection,
                    child: child!,
                  ),
            home: AuthScaffold(
              onBackPressed: withBackAction ? () {} : null,
              backTooltip: withBackAction ? 'Back' : null,
              child: const SizedBox(height: 120),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return cubit;
  }

  /// How much the label is visually scaled down (1.0 = not at all).
  double renderedScaleOf(WidgetTester tester, Finder label) =>
      tester.getRect(label).width / tester.getSize(label).width;

  /// The label's box is as tall as its text needs. A fixed-height parent
  /// would squeeze it and Flutter would clip the glyphs silently, with no
  /// overflow error.
  void expectNotClippedVertically(WidgetTester tester, Finder label) {
    final RenderParagraph paragraph = tester.renderObject<RenderParagraph>(
      label,
    );
    final double needed = paragraph.getMinIntrinsicHeight(paragraph.size.width);
    expect(
      paragraph.size.height,
      greaterThanOrEqualTo(needed - 0.01),
      reason: '$label is squeezed vertically',
    );
  }

  void expectFullyOnScreen(WidgetTester tester, Finder finder, double width) {
    final Rect rect = tester.getRect(finder);
    expect(rect.left, greaterThanOrEqualTo(0), reason: '$finder left edge');
    expect(rect.right, lessThanOrEqualTo(width), reason: '$finder right edge');
  }

  group('fits without overflow', () {
    for (final double width in <double>[320, 360]) {
      for (final double textScale in <double>[1.0, 1.3, 2.0]) {
        for (final Locale locale in const <Locale>[
          Locale('en'),
          Locale('de'),
        ]) {
          for (final bool withBackAction in <bool>[false, true]) {
            testWidgets('${width.toInt()}dp, ${textScale}x text, '
                '${locale.languageCode}, '
                '${withBackAction ? 'with' : 'without'} back action', (
              WidgetTester tester,
            ) async {
              await pumpAuthShell(
                tester,
                width: width,
                textScale: textScale,
                locale: locale,
                withBackAction: withBackAction,
              );

              expect(tester.takeException(), isNull);
              // Both language names stay visible, on screen, untruncated.
              for (final String label in <String>['English', 'Deutsch']) {
                expect(find.text(label), findsOneWidget);
                expectFullyOnScreen(tester, find.text(label), width);
                expectNotClippedVertically(tester, find.text(label));
              }
              // The switcher never covers the back action.
              if (withBackAction) {
                final Rect back = tester.getRect(find.byType(IconButton));
                final Rect english = tester.getRect(find.text('English'));
                expect(english.left, greaterThanOrEqualTo(back.right));
              }
            });
          }
        }
      }
    }
  });

  testWidgets('is visually unchanged when it already fits', (
    WidgetTester tester,
  ) async {
    await pumpAuthShell(
      tester,
      width: 360,
      textScale: 1.0,
      locale: const Locale('en'),
      withBackAction: true,
    );

    expect(renderedScaleOf(tester, find.text('English')), 1.0);
    expect(renderedScaleOf(tester, find.text('Deutsch')), 1.0);
    // The top bar keeps its 48 dp touch-target height.
    final Finder topBar = find
        .ancestor(of: find.byType(LanguageSwitcher), matching: find.byType(Row))
        .first;
    expect(tester.getSize(topBar).height, AppDimensions.minTapTarget);
  });

  testWidgets('never shrinks on a large screen, even at 2.0x', (
    WidgetTester tester,
  ) async {
    await pumpAuthShell(
      tester,
      width: 1000,
      textScale: 2.0,
      locale: const Locale('de'),
      withBackAction: true,
    );

    expect(tester.takeException(), isNull);
    expect(renderedScaleOf(tester, find.text('English')), 1.0);
    expect(renderedScaleOf(tester, find.text('Deutsch')), 1.0);
    expectNotClippedVertically(tester, find.text('Deutsch'));
  });

  testWidgets('shrinks only as much as needed at 2.0x on 320dp', (
    WidgetTester tester,
  ) async {
    await pumpAuthShell(
      tester,
      width: 320,
      textScale: 2.0,
      locale: const Locale('de'),
      withBackAction: true,
    );

    final double scale = renderedScaleOf(tester, find.text('Deutsch'));
    expect(scale, lessThan(1.0));
    expect(scale, greaterThan(0.0));
    // The switcher fills exactly the space between the back action and the
    // top bar's end padding, so it is never smaller than it must be.
    final Rect switcher = tester.getRect(find.byType(LanguageSwitcher));
    final Rect back = tester.getRect(find.byType(IconButton));
    expect(switcher.left, closeTo(back.right, 0.01));
    expect(switcher.right, closeTo(320 - _topBarSidePadding, 0.01));
  });

  testWidgets('both languages stay tappable at 2.0x on 320dp and switch the '
      'UI language', (WidgetTester tester) async {
    final LocaleCubit cubit = await pumpAuthShell(
      tester,
      width: 320,
      textScale: 2.0,
      locale: const Locale('en'),
      withBackAction: true,
    );

    await tester.tap(find.text('Deutsch'));
    await tester.pumpAndSettle();
    expect(cubit.state, const Locale('de'));

    await tester.tap(find.text('English'));
    await tester.pumpAndSettle();
    expect(cubit.state, const Locale('en'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps its localized accessibility label at 2.0x on 320dp', (
    WidgetTester tester,
  ) async {
    final SemanticsHandle semantics = tester.ensureSemantics();
    final LocaleCubit cubit = await pumpAuthShell(
      tester,
      width: 320,
      textScale: 2.0,
      locale: const Locale('en'),
    );

    expect(find.bySemanticsLabel(RegExp('^Select language')), findsOneWidget);

    cubit.emit(const Locale('de'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp('^Sprache auswählen')), findsOneWidget);
    // Each option is its own tappable button node, and exactly the active
    // language is announced as selected (not conveyed by colour alone).
    void expectOptions({required String selected}) {
      for (final String label in <String>['English', 'Deutsch']) {
        final SemanticsData data = tester
            .getSemantics(find.text(label))
            .getSemanticsData();
        expect(data.label, label);
        expect(data.hasAction(SemanticsAction.tap), isTrue, reason: label);
        final SemanticsFlags flags = data.flagsCollection;
        expect(flags.isButton, isTrue, reason: label);
        expect(flags.isInMutuallyExclusiveGroup, isTrue, reason: label);
        // Explicitly true/false (not "not applicable") so screen readers
        // announce the state of both options.
        expect(
          flags.isSelected,
          label == selected ? Tristate.isTrue : Tristate.isFalse,
          reason: '$label selected state',
        );
      }
    }

    expectOptions(selected: 'Deutsch');
    cubit.emit(const Locale('en'));
    await tester.pumpAndSettle();
    expectOptions(selected: 'English');
    semantics.dispose();
  });

  group('account page', () {
    late AppTestHarness app;

    setUp(() => app = AppTestHarness());
    tearDown(() => app.dispose());

    for (final double width in <double>[320, 800]) {
      for (final double textScale in <double>[1.0, 2.0]) {
        for (final Locale locale in const <Locale>[
          Locale('en'),
          Locale('de'),
        ]) {
          testWidgets('${width.toInt()}dp, ${textScale}x text, '
              '${locale.languageCode}: switcher fits and works', (
            WidgetTester tester,
          ) async {
            tester.view.physicalSize = Size(width, 900);
            tester.view.devicePixelRatio = 1;
            tester.platformDispatcher.textScaleFactorTestValue = textScale;
            addTearDown(tester.view.reset);
            addTearDown(
              tester.platformDispatcher.clearTextScaleFactorTestValue,
            );

            await app.configure(
              user: adminUser,
              initialLocation: AppRoutes.account,
              localeCode: locale.languageCode,
            );
            await app.pump(tester);
            final LocaleCubit cubit = tester
                .element(find.byType(LanguageSwitcher))
                .read<LocaleCubit>();
            expect(cubit.state, locale);

            await tester.ensureVisible(find.byType(LanguageSwitcher));
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);

            for (final String label in <String>['English', 'Deutsch']) {
              final Finder option = find.descendant(
                of: find.byType(LanguageSwitcher),
                matching: find.text(label),
              );
              expect(option, findsOneWidget);
              expectFullyOnScreen(tester, option, width);
              expectNotClippedVertically(tester, option);
            }

            final String other = locale.languageCode == 'en'
                ? 'Deutsch'
                : 'English';
            await tester.tap(
              find.descendant(
                of: find.byType(LanguageSwitcher),
                matching: find.text(other),
              ),
            );
            await tester.pumpAndSettle();
            expect(
              cubit.state.languageCode,
              locale.languageCode == 'en' ? 'de' : 'en',
            );
            expect(tester.takeException(), isNull);
          });
        }
      }
    }
  });

  group('directionality', () {
    for (final TextDirection direction in TextDirection.values) {
      testWidgets('sits at the end of the top bar in ${direction.name} at '
          '2.0x on 320dp', (WidgetTester tester) async {
        await pumpAuthShell(
          tester,
          width: 320,
          textScale: 2.0,
          locale: const Locale('de'),
          withBackAction: true,
          forceDirection: direction,
        );

        expect(tester.takeException(), isNull);
        final Rect switcher = tester.getRect(find.byType(LanguageSwitcher));
        final Rect back = tester.getRect(find.byType(IconButton));
        if (direction == TextDirection.ltr) {
          expect(back.left, lessThan(switcher.left));
          expect(switcher.right, closeTo(320 - _topBarSidePadding, 0.01));
        } else {
          expect(back.left, greaterThan(switcher.left));
          expect(switcher.left, closeTo(_topBarSidePadding, 0.01));
        }
        // Option order follows the reading direction (English first).
        final double englishX = tester.getCenter(find.text('English')).dx;
        final double germanX = tester.getCenter(find.text('Deutsch')).dx;
        expect(
          direction == TextDirection.ltr
              ? englishX < germanX
              : englishX > germanX,
          isTrue,
        );
      });
    }
  });
}
