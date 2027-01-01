import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:littlelove/theme/love_toast.dart';

void main() {
  testWidgets('showLoveToast shows the message, then auto-dismisses', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () =>
                    showLoveToast(context, 'Copied', icon: Icons.check),
                child: const Text('go'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('go'));
    await tester.pump(); // insert the overlay entry
    await tester.pump(const Duration(milliseconds: 260)); // slide + fade in
    expect(find.text('Copied'), findsOneWidget);

    // Holds ~1.5s, then fades out and removes itself.
    await tester.pump(const Duration(milliseconds: 1500));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text('Copied'), findsNothing);
  });

  testWidgets('the message has no debug underline over a page without a '
      'Material', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => GestureDetector(
            onTap: () => showLoveToast(context, 'Saved'),
            child: const SizedBox.expand(child: Text('go')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pump();
    final text = tester.widget<RichText>(
      find.descendant(of: find.text('Saved'), matching: find.byType(RichText)),
    );
    expect(text.text.style?.decoration, isNot(TextDecoration.underline));
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
  });
}
