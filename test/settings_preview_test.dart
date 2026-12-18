// previewSettings: what the settings make, for the preview under the fields.

import 'dart:math';

import 'package:decoy_contacts/contact_actions.dart';
import 'package:decoy_contacts/fake_contacts_core.dart';
import 'package:decoy_contacts/settings_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'in_memory_contacts_gateway.dart';

Settings settings({
  String last = 'Zen, Zima',
  String first = 'Zoe, Zach',
  String phone = kDefaultPhoneTemplate,
  String email = kDefaultEmailTemplate,
}) =>
    Settings(
      lastNamesText: last,
      firstNamesText: first,
      phoneTemplateText: phone,
      emailTemplateText: email,
    );

/// The seed of the example's phone number in these tests.
const int kSeed = 1;

/// The digits the example's phone number gets with [seed], as many as
/// [count].
String digits(int count, {int seed = kSeed}) {
  final random = Random(seed);
  return [for (var i = 0; i < count; i++) random.nextInt(10)].join();
}

SettingsPreview preview(Settings settings, {int seed = kSeed}) =>
    previewSettings(settings, sampleSeed: seed);

void main() {
  test('the defaults: 27 last names x 28 first names, starting with Zoe Zen',
      () {
    final defaults = preview(Settings.defaults);
    expect(defaults.lastNameCount, 27);
    expect(defaults.firstNameCount, 28);
    expect(defaults.combinations, 756);
    expect(defaults.sample, (
      name: 'Zoe Zen',
      phone: '+447700900${digits(3)}',
      email: 'Zoe.Zen@example.com'
    ));
  });

  test('counts each name once, as Create does', () {
    final counted =
        preview(settings(last: ' Zen, Zima,, Zen ,', first: 'Zoe,Zoe, ,Zach'));
    expect((counted.lastNameCount, counted.firstNameCount, counted.combinations),
        (2, 2, 4));
  });

  test('the example is the first last name with the first first name', () {
    expect(preview(settings(last: 'Zima, Zen', first: 'Zach, Zoe')).sample, (
      name: 'Zach Zima',
      phone: '+447700900${digits(3)}',
      email: 'Zach.Zima@example.com'
    ));
  });

  test('templates are trimmed; an empty one means no phone or email', () {
    expect(preview(settings(phone: '  +447700900nnn ', email: ' ')).sample,
        (name: 'Zoe Zen', phone: '+447700900${digits(3)}', email: ''));
    expect(preview(settings(phone: '', email: 'LAST@example.org')).sample,
        (name: 'Zoe Zen', phone: '', email: 'Zen@example.org'));
  });

  test("the example's phone number keeps its digits while the names change; "
      'each n of the template gets the next one', () {
    final phone = preview(Settings.defaults).sample!.phone;
    for (final s in [
      settings(),
      settings(last: 'Zima', first: 'Zach'),
      settings(last: 'Zeta, Zen', email: ''),
    ]) {
      expect(preview(s).sample!.phone, phone, reason: '$s');
    }
    expect(preview(settings(phone: '+447700900nnnn')).sample!.phone,
        '+447700900${digits(4)}');
    expect(preview(settings(phone: '+1 (nn) 555-01n')).sample!.phone,
        '+1 (${digits(2)}) 555-01${digits(3)[2]}');
    expect(preview(settings(phone: '+447700900123')).sample!.phone,
        '+447700900123');
  });

  test('the phone number is random if the template has an n', () {
    for (final (phone, random) in [
      (kDefaultPhoneTemplate, true),
      ('+4477009001n3', true),
      ('+447700900123', false),
      ('+447700900NNN', false),
      ('', false),
    ]) {
      expect(preview(settings(phone: phone)).phoneIsRandom, random,
          reason: '"$phone"');
    }
  });

  test('another seed gives other digits', () {
    final numbers = {
      for (var seed = 0; seed < 20; seed++)
        preview(Settings.defaults, seed: seed).sample!.phone,
    };
    expect(numbers.length, greaterThan(15));
    expect(numbers, everyElement(matches(RegExp(r'^\+447700900\d{3}$'))));
  });

  test('no example when either name list is empty', () {
    for (final (last, first) in [('', 'Zoe'), ('Zen', ' , '), ('', '')]) {
      final none = preview(settings(last: last, first: first));
      expect(none.sample, isNull, reason: '"$last" / "$first"');
      expect(none.combinations, 0);
    }
    expect(preview(settings(last: '')).firstNameCount, 2);
    expect(preview(settings(first: '')).lastNameCount, 2);
  });

  test('long lists', () {
    final names = [for (var i = 0; i < 2000; i++) 'Z$i'].join(',');
    final long = preview(settings(last: names, first: names));
    expect(long.combinations, 4000000);
    expect(long.sample!.name, 'Z0 Z0');
  });

  group('the example has the name and email of the first contact Create '
      'makes, and a phone number of the same form', () {
    for (final (what, s) in [
      ('defaults', Settings.defaults),
      ('untidy lists, custom templates', settings(
          last: ' Zima ,Zen,Zima', first: ',Zach , Zoe',
          phone: ' +1 555 01nn ', email: 'first-LAST.FIRST@example.net')),
      ('no phone, no email', settings(phone: ' ', email: '')),
      ('a template without placeholders', settings(phone: '+447700900123')),
    ]) {
      test(what, () async {
        SharedPreferences.setMockInitialValues({});
        final book = InMemoryContactsGateway();
        final result = await createFakeContacts(book, const LedgerStore(), s,
            random: Random(2));
        expect(result!.created, preview(s).combinations);

        final sample = preview(s).sample!;
        // The first contact of the first call (chunk).
        final first = book.createAllCalls.first.first;
        expect((name: '${first.first} ${first.last}', email: first.email),
            (name: sample.name, email: sample.email));
        // The template with a digit for each n: random ones, so not the
        // same.
        final form = RegExp(
            '^${RegExp.escape(s.phoneTemplate).replaceAll('n', r'\d')}\$');
        expect(first.phone, matches(form));
        expect(sample.phone, matches(form));
      });
    }
  });
}
