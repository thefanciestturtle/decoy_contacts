// Create and Delete against the device's real address book (the Android
// contacts provider), through the app's UI.
//
// These tests add and delete contacts, so they need an emulator whose
// address book is empty, with the contacts permission already granted.
// tool/integration_test.sh sets that up and runs them. Each test checks that
// the address book is empty before it starts, and leaves it empty again.

import 'dart:async';
import 'dart:convert';

import 'package:decoy_contacts/about_page.dart'
    show AboutPage, kAppVersion, kLicensePackage;
import 'package:decoy_contacts/contact_actions.dart'
    show kCreateChunkSize, kDeleteChunkSize;
import 'package:decoy_contacts/contacts_gateway.dart'
    show NewContact, StoredContact;
import 'package:decoy_contacts/fake_contacts_core.dart';
import 'package:decoy_contacts/flutter_contacts_gateway.dart';
import 'package:decoy_contacts/main.dart';
import 'package:decoy_contacts/settings_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_contacts/flutter_contacts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test/focus_helpers.dart';
import '../test/talkback_announcements.dart';

/// 2 last names x 2 first names, so Create makes the four fakes in [kFakes].
const Map<String, String> kSettings = {
  SettingsStore.kLastNamesKey: 'Zen, Zima',
  SettingsStore.kFirstNamesKey: 'Zoe, Zach',
  SettingsStore.kPhoneTemplateKey: '+447700900nnn',
  SettingsStore.kEmailTemplateKey: 'FIRST.LAST@example.com',
};

/// The fakes [kSettings] gives, with their email address. Written out by
/// hand rather than generated with the app's code. Each gets its own random
/// number in the UK drama range (see [kDramaRange]).
const Map<String, String> kFakes = {
  'Zoe Zen': 'Zoe.Zen@example.com',
  'Zach Zen': 'Zach.Zen@example.com',
  'Zoe Zima': 'Zoe.Zima@example.com',
  'Zach Zima': 'Zach.Zima@example.com',
};

/// A number the template of [kSettings] gives: +44 7700 900000 to 900999.
final Matcher kDramaRange = matches(RegExp(r'^\+447700900\d{3}$'));

typedef RealContact = ({String first, String last, String? phone, String? email});

/// "Real" contacts that every test starts with. None of them is one of the
/// fakes, so Delete must leave all of them alone.
const List<RealContact> kRealContacts = [
  (first: 'Alice', last: 'Example', phone: '+15555550103', email: 'alice@example.org'),
  // Its name starts like a fake's.
  (first: 'Zoe', last: 'Zenith', phone: '+15555550102', email: null),
  (first: 'Bob', last: 'Example', phone: null, email: 'bob@example.org'),
];

/// An account for contacts that aren't stored on the device. It isn't
/// registered with Android, but the contacts provider accepts it. Deleting
/// such a contact only marks its raw contact as deleted (normally a sync
/// adapter removes it later), so one hidden raw contact is left behind;
/// tool/integration_test.sh --wipe-contacts clears it.
const Account kOtherAccount =
    Account(id: '', name: 'Other account', type: 'com.example.contacts');

const String kCreate = 'Create Fake Contacts';
const String kDelete = 'Delete Fake Contacts';

const Duration kActionTimeout = Duration(seconds: 60);

/// The device's address book, but while [stop] is set, Create and Delete
/// do the first [after] fakes and then fail, as when a later batch fails
/// (the call then doesn't say what it did).
class StopsPartway extends FlutterContactsGateway {
  StopsPartway(this.after);

  final int after;
  bool stop = true;

  @override
  Future<List<String>> createAll(List<NewContact> contacts) async {
    if (!stop) return super.createAll(contacts);
    await super.createAll(contacts.take(after).toList());
    throw Exception('stopped on purpose');
  }

  @override
  Future<void> deleteRawContacts(List<String> rawContactIds) async {
    if (!stop) return super.deleteRawContacts(rawContactIds);
    await super.deleteRawContacts(rawContactIds.take(after).toList());
    throw Exception('stopped on purpose');
  }
}

/// The device's address book, but the create call numbered [hangOn] (from
/// 0) creates its contacts and then never returns, as if the app had been
/// killed during it.
class HangsAfterCreating extends FlutterContactsGateway {
  HangsAfterCreating(this.hangOn);

  final int hangOn;
  int calls = 0;

  @override
  Future<List<String>> createAll(List<NewContact> contacts) async {
    final ids = await super.createAll(contacts);
    if (calls++ == hangOn) await Completer<void>().future;
    return ids;
  }
}

/// The device's address book, but just before Delete's first delete call
/// (so after Delete has checked the fakes), the [real] contact arrives in
/// another account, as a sync could bring it in. It has the name of a fake,
/// and Android merges contacts of different accounts that have the same
/// name, so it ends up in that fake's contact. (On API 36 the merged contact
/// gets a new contact ID.)
class RealContactArrivesBeforeDelete extends FlutterContactsGateway {
  RealContactArrivesBeforeDelete(this.real);

  final RealContact real;

  /// Once [real] has arrived: the raw contact IDs of the fake's contact
  /// before, and of the contact [real] is part of after; and [real]'s own.
  List<String>? fakeRawIds, mergedRawIds;
  String? rawId;

  @override
  Future<void> deleteRawContacts(List<String> rawContactIds) async {
    if (rawId == null) await _arrive();
    return super.deleteRawContacts(rawContactIds);
  }

  Future<void> _arrive() async {
    final name = '${real.first} ${real.last}';
    fakeRawIds = rawIdsOf((await readAddressBook())
        .values
        .singleWhere((c) => c.displayName == name));
    // The ID of the contact it is part of.
    final [id] = await FlutterContacts.createAll([
      Contact(
        name: Name(first: real.first, last: real.last),
        phones: [if (real.phone != null) Phone(number: real.phone!)],
        emails: [if (real.email != null) Email(address: real.email!)],
      ),
    ], account: kOtherAccount);
    mergedRawIds = rawIdsOf((await readAddressBook())[id]!);
    rawId = mergedRawIds!.singleWhere((r) => !fakeRawIds!.contains(r));
  }
}

/// The device's address book, but a read leaves out the raw contacts in
/// [missed] though they exist, as when Android moves a raw contact to
/// another contact between the reader's queries (C18).
class ReadsMiss extends FlutterContactsGateway {
  ReadsMiss(this.missed);

  final Set<String> missed;

  @override
  Future<List<StoredContact>> getAll({List<String>? ids}) async => [
        for (final c in await super.getAll(ids: ids))
          if (c.rawContacts.any((r) => !missed.contains(r.id)))
            StoredContact(id: c.id, rawContacts: [
              for (final r in c.rawContacts)
                if (!missed.contains(r.id)) r,
            ]),
      ];
}

/// The device's address book, but each create call waits a moment first,
/// so a test can tap Stop while the first one runs.
class SlowCreate extends FlutterContactsGateway {
  const SlowCreate();

  @override
  Future<List<String>> createAll(List<NewContact> contacts) async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    return super.createAll(contacts);
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    // Without the permission the app would show the system dialog, and the
    // test would wait for a tap that never comes.
    final status =
        await FlutterContacts.permissions.check(PermissionType.readWrite);
    if (status != PermissionStatus.granted) {
      fail('The contacts permission is not granted ($status). Grant it before '
          'running these tests; tool/integration_test.sh does that.');
    }
  });

  testWidgets('Create adds each fake with its phone and email, and a second '
      'Create adds none', (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    await launchApp(tester);
    await expectStatus(tester, 'No fake contacts on this phone.');
    // The preview under the fields shows the first of kFakes, with a random
    // number.
    expect(
        tester.widget<Text>(find.byKey(const Key('Preview'))).data,
        matches(RegExp(r'^2 last names × 2 first names = 4 fake contacts\.\n'
            r'For example: Zoe Zen · \+447700900\d{3} · Zoe\.Zen@example\.com$')));

    await tapAndCancel(tester, kCreate, 'Create 4 fake contacts?');
    expect(describeAll(await readAddressBook()), describeAll(real));
    expect(await storedLedger(), isEmpty);

    expect(
        await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 4 fake contacts?'),
        'Created 4 fake contacts.');
    await expectStatus(tester, '4 fake contacts on this phone.');

    final book = await readAddressBook();
    final fakes = book.values.where((c) => !real.containsKey(c.id)).toList();
    expect(fakes.map((c) => c.displayName), unorderedEquals(kFakes.keys));
    for (final fake in fakes) {
      expect(phonesOf(fake), [kDramaRange], reason: fake.displayName);
      expect(emailsOf(fake), [kFakes[fake.displayName]],
          reason: fake.displayName);
      expect(rawIdsOf(fake), hasLength(1), reason: fake.displayName);
    }
    // U11: each its own number, also those with the same last name.
    expect({for (final fake in fakes) ...phonesOf(fake)}, hasLength(4));
    expectUnchanged(book, real);

    // The ledger records each fake's raw contact with its details.
    expect(await storedLedger(), {
      for (final fake in fakes)
        rawIdsOf(fake).single: {
          'name': fake.displayName,
          'phone': phonesOf(fake).single,
          'email': kFakes[fake.displayName],
        },
    });
    final ledgerAfterFirst = await storedLedger();

    expect(await tapAndWaitForResult(tester, kCreate),
        'Nothing to create. 4 fake contacts already exist.');
    expect(describeAll(await readAddressBook()), describeAll(book));
    expect(await storedLedger(), ledgerAfterFirst);

    // U4: these settings give no warnings, and without last names Create
    // is disabled (the preview says why).
    for (final key in ['PhoneNumberTemplate', 'EmailAddressTemplate']) {
      expect(tester.widget<TextField>(find.byKey(Key(key))).decoration!.helper,
          isNull, reason: key);
    }
    await tester.enterText(find.byKey(const Key('LastNames')), '');
    await tester.pumpAndSettle();
    expect(createButtonEnabled(tester), isFalse);
    expect(tester.widget<Text>(find.byKey(const Key('Preview'))).data,
        endsWith('\nEnter at least one last name.'));
    await tester.enterText(find.byKey(const Key('LastNames')), 'Zen, Zima');
    await tester.pumpAndSettle();
    expect(createButtonEnabled(tester), isTrue);
  });

  testWidgets('Delete removes the fakes, and every real contact survives',
      (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    await launchApp(tester);
    expect(
        await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 4 fake contacts?'),
        'Created 4 fake contacts.');
    final withFakes = await readAddressBook();
    expect(withFakes, hasLength(real.length + kFakes.length));
    final ledgerWithFakes = await storedLedger();

    await expectStatus(tester, '4 fake contacts on this phone.');
    await tapAndCancel(tester, kDelete, 'Delete 4 fake contacts?');
    await expectStatus(tester, '4 fake contacts on this phone.');
    expect(describeAll(await readAddressBook()), describeAll(withFakes));
    expect(await storedLedger(), ledgerWithFakes);

    expect(
        await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 4 fake contacts?'),
        'Deleted 4 fake contacts.');
    await expectStatus(tester, 'No fake contacts on this phone.');

    final book = await readAddressBook();
    expect(describeAll(book), describeAll(real));
    expect(await storedLedger(), isEmpty);

    expect(await tapAndWaitForResult(tester, kDelete),
        'No fake contacts to delete.');
    expect(describeAll(await readAddressBook()), describeAll(real));
  });

  testWidgets('Delete leaves alone a fake that Android merged into a real '
      'contact', (tester) async {
    await startWithEmptyAddressBook(tester);
    // Same name as a fake but other details, in another account, as if
    // synced from an online account. Android links contacts that have the
    // same name and come from different accounts, so the fake "Zach Zima"
    // (which is stored on the device) ends up inside this contact.
    final synced = await seed(
      [(first: 'Zach', last: 'Zima', phone: '+15555550104', email: null)],
      account: kOtherAccount,
    );
    final zachRawId = rawIdsOf(synced.values.single).single;
    final real = await seed(kRealContacts);
    await launchApp(tester);

    expect(
        await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 4 fake contacts?'),
        'Created 4 fake contacts.');
    // Linking can give the contact a new contact ID; its raw contact keeps
    // its ID.
    final merged = contactWithRawId(await readAddressBook(), zachRawId);
    expect(merged.displayName, 'Zach Zima');
    expect(rawIdsOf(merged), hasLength(2),
        reason: 'Android should have linked the fake Zach Zima into the real '
            'one: $merged');
    // The linked fake isn't counted: its details can't be checked.
    await expectStatus(tester, '3 fake contacts on this phone.');

    expect(
        await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 3 fake contacts?'),
        'Deleted 3 fake contacts. 1 was merged with another contact and '
        'was left alone.');
    // The linked fake is still there, so it doesn't say there are none.
    await expectStatus(tester, 'No fake contacts this app can delete.');

    final book = await readAddressBook();
    expect(book, hasLength(real.length + 1));
    expectUnchanged(book, real);
    // The linked contact is still there, fake and all.
    final zach = contactWithRawId(book, zachRawId);
    expect(rawIdsOf(zach), unorderedEquals(rawIdsOf(merged)));
    expect(phonesOf(zach), contains('+15555550104'));
  });

  testWidgets('C17: a real contact that Android merges into a fake\'s contact '
      'after Delete checked it, and before the delete, survives',
      (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    final gateway = RealContactArrivesBeforeDelete(
        (first: 'Zoe', last: 'Zen', phone: '+15555550101', email: null));
    await launchApp(tester, contacts: gateway);
    expect(
        await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 4 fake contacts?'),
        'Created 4 fake contacts.');
    await expectStatus(tester, '4 fake contacts on this phone.');

    expect(
        await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 4 fake contacts?'),
        'Deleted 4 fake contacts.');
    // The race happened: Android merged the real Zoe Zen into the fake Zoe
    // Zen's contact after Delete had checked it.
    expect(gateway.fakeRawIds, hasLength(1));
    expect(gateway.mergedRawIds,
        unorderedEquals([...gateway.fakeRawIds!, gateway.rawId]),
        reason: 'Android should have merged the real Zoe Zen into the fake');

    // All four fakes are gone, and only they: the real Zoe Zen is still
    // there, on its own.
    final book = await readAddressBook();
    final zoe = contactWithRawId(book, gateway.rawId!);
    expect(rawIdsOf(zoe), [gateway.rawId],
        reason: 'the fake Zoe Zen should be gone from it');
    expect(zoe.displayName, 'Zoe Zen');
    expect(phonesOf(zoe), ['+15555550101']);
    expectUnchanged(book, real);
    expect(book, hasLength(real.length + 1));
    expect(await storedLedger(), isEmpty);
    await expectStatus(tester, 'No fake contacts on this phone.');
  });

  testWidgets("C17: the app's delete deletes exactly the raw contacts it is "
      'given, not the others of their contacts; without them, nothing',
      (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    // One stored on the phone, as a fake is, and one in another account
    // with the same name, which Android merges into its contact. Returns
    // the contact it is part of.
    Future<Contact> add(String phone, {Account? account}) async {
      final [id] = await FlutterContacts.createAll([
        Contact(
          name: const Name(first: 'Zoe', last: 'Zen'),
          phones: [Phone(number: phone)],
        ),
      ], account: account);
      return (await readAddressBook())[id]!;
    }

    final fakeRaw = rawIdsOf(await add('+447700900010')).single;
    final merged = await add('+15555550101', account: kOtherAccount);
    expect(rawIdsOf(merged), hasLength(2),
        reason: 'Android should have merged them: $merged');
    final otherRaw = rawIdsOf(merged).singleWhere((r) => r != fakeRaw);

    // Without the IDs it fails; with none, or one that isn't there, it does
    // nothing.
    const gateway = FlutterContactsGateway();
    final before = describeAll(await readAddressBook());
    for (final arguments in [null, <String, Object?>{}, {'ids': null}]) {
      await expectLater(
          kRawContactsChannel.invokeMethod<void>(kDeleteRawContacts, arguments),
          throwsA(isA<PlatformException>()
              .having((e) => e.code, 'code', 'delete_failed')),
          reason: '$arguments');
    }
    await gateway.deleteRawContacts([]);
    await gateway.deleteRawContacts(['999999']);
    expect(describeAll(await readAddressBook()), before);

    await gateway.deleteRawContacts([fakeRaw]);
    final book = await readAddressBook();
    final zoe = contactWithRawId(book, otherRaw);
    expect(rawIdsOf(zoe), [otherRaw]);
    expect(phonesOf(zoe), ['+15555550101']);
    expectUnchanged(book, real);
    expect(book, hasLength(real.length + 1));
    // Once it is gone, its ID is passed over.
    await gateway.deleteRawContacts([fakeRaw]);
    expect(describeAll(await readAddressBook()), describeAll(book));
  });

  testWidgets('C18: the app asks the provider which raw contacts exist: '
      'those deleted or never there are left out, also past a batch of 900',
      (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    final [alive, goner, third] = [
      for (final c in real.values.take(3)) rawIdsOf(c).single
    ];
    const gateway = FlutterContactsGateway();
    await gateway.deleteRawContacts([goner]);

    expect(await gateway.existingRawContacts([goner, '999999']), isEmpty);
    expect(await gateway.existingRawContacts([]), isEmpty);
    expect(await gateway.existingRawContacts([goner, alive, '999999']),
        {alive});
    // One in another account is only marked as deleted (a sync adapter
    // would remove it later): it is gone for the user.
    final [synced] = await FlutterContacts.createAll([
      const Contact(name: Name(first: 'Sync', last: 'Ed')),
    ], account: kOtherAccount);
    final syncedRaw = rawIdsOf((await readAddressBook())[synced]!).single;
    expect(await gateway.existingRawContacts([syncedRaw, alive]),
        {syncedRaw, alive});
    await gateway.deleteRawContacts([syncedRaw]);
    expect(await gateway.existingRawContacts([syncedRaw, alive]), {alive});

    // The ends of lists that need more than one query (900 IDs each).
    final others = [for (var i = 0; i < 1000; i++) '${900000 + i}'];
    expect(await gateway.existingRawContacts([alive, ...others, goner]),
        {alive});
    expect(
        await gateway.existingRawContacts(
            [third, ...others.take(899), alive, ...others]),
        {third, alive});
    expect(
        await gateway.existingRawContacts([...others, third, ...others]),
        {third});

    // Without the IDs it fails, and doesn't answer "none".
    for (final arguments in [null, <String, Object?>{}, {'ids': null}]) {
      await expectLater(
          kRawContactsChannel.invokeMethod<void>(kExistingRawContacts, arguments),
          throwsA(isA<PlatformException>()
              .having((e) => e.code, 'code', 'existing_failed')),
          reason: '$arguments');
    }
    expect(describeAll(await readAddressBook()),
        describeAll({...real}..remove(real.keys.elementAt(1))));
  });

  testWidgets('C18: a fake the read misses keeps its entry; Create makes no '
      'second one, Delete leaves it for later; a fake the user deleted is '
      'dropped', (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    await launchApp(tester);
    await tapAndWaitForResult(tester, kCreate, confirm: 'Create 4 fake contacts?');
    final book = await readAddressBook();
    String rawOf(String name) => rawIdsOf(
        book.values.singleWhere((c) => c.displayName == name)).single;
    final zoeZen = rawOf('Zoe Zen');
    final ledger = await storedLedger();
    expect(ledger.keys, hasLength(4));

    // The reads miss Zoe Zen, which is there.
    final misses = ReadsMiss({zoeZen});
    await launchApp(tester, contacts: misses);
    expect(await tapAndWaitForResult(tester, kCreate),
        'Nothing to create. 4 fake contacts already exist.');
    expect(await storedLedger(), ledger);
    expect(describeAll(await readAddressBook()), describeAll(book));

    expect(await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 3 fake contacts?'),
        'Deleted 3 fake contacts.');
    expect(await storedLedger(), {zoeZen: ledger[zoeZen]});
    final left = await readAddressBook();
    expect([for (final c in left.values) c.displayName],
        containsAll(['Zoe Zen']));
    expect(left, hasLength(real.length + 1));

    // Once the read sees it, Delete removes it.
    await launchApp(tester);
    expect(await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 1 fake contact?'),
        'Deleted 1 fake contact.');
    expect(await storedLedger(), isEmpty);
    expect(describeAll(await readAddressBook()), describeAll(real));

    // One the user deleted is dropped from the ledger, not kept.
    await tapAndWaitForResult(tester, kCreate, confirm: 'Create 4 fake contacts?');
    final again = await readAddressBook();
    final goner = again.values.singleWhere((c) => c.displayName == 'Zach Zima');
    final gonerRaw = rawIdsOf(goner).single;
    await FlutterContacts.deleteAll([goner.id!]);
    expect(await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 1 fake contact?'),
        'Created 1 fake contact. 3 already existed.');
    final after = await storedLedger();
    expect(after.keys, hasLength(4));
    expect(after.keys, isNot(contains(gonerRaw)));
  });

  testWidgets('C15: Android merges two contacts stored on the phone whose '
      'names are the same words in another order, or the same letters run '
      'together, if they share a phone number or email address',
      (tester) async {
    await startWithEmptyAddressBook(tester);
    // Creates one contact, on its own (not in one batch with the others),
    // and returns its raw contact ID. (Not its contact ID: merging can
    // change that.)
    final seen = <String>{};
    Future<String> add(String first, String last,
        {String? phone, String? email}) async {
      final id = await FlutterContacts.create(Contact(
        name: Name(first: first, last: last),
        phones: [if (phone != null) Phone(number: phone)],
        emails: [if (email != null) Email(address: email)],
      ));
      final contact = await FlutterContacts.get(id,
          properties: {ContactProperty.identifiers});
      final raw = rawIdsOf(contact!).where((r) => !seen.contains(r)).single;
      seen.add(raw);
      return raw;
    }

    final sharedPhone = [
      await add('Zena', 'Zen', phone: '+447700900010'),
      await add('Zen', 'Zena', phone: '+447700900010'),
    ];
    final sharedEmail = [
      await add('Zach', 'Zen', email: 'zach@example.org'),
      await add('Zen', 'Zach', email: 'zach@example.org'),
    ];
    // Not only the words in another order: the same letters, run together.
    final sameLetters = [
      await add('Ann', 'Abel', phone: '+447700900020'),
      await add('Anna', 'Bel', phone: '+447700900020'),
    ];
    final otherPhones = [
      await add('Zoe', 'Zima', phone: '+447700900030'),
      await add('Zima', 'Zoe', phone: '+447700900031'),
    ];
    final noPhone = [await add('Zola', 'Zen'), await add('Zen', 'Zola')];

    final book = await readAddressBook();
    List<String> contactRawIds(String raw) =>
        rawIdsOf(contactWithRawId(book, raw));
    for (final (what, raws) in [
      ('a shared phone number', sharedPhone),
      ('a shared email address', sharedEmail),
      ('the same letters and a shared phone number', sameLetters),
    ]) {
      expect(contactRawIds(raws.first), unorderedEquals(raws),
          reason: 'merged by $what: ${describeAll(book)}');
    }
    for (final (what, raws) in [
      ('other phone numbers', otherPhones),
      ('no phone number or email address', noPhone),
    ]) {
      for (final raw in raws) {
        expect(contactRawIds(raw), [raw],
            reason: 'kept apart with $what: ${describeAll(book)}');
      }
    }
  });

  testWidgets("C15: the app's reader lists the contacts the plugin lists, "
      'each raw contact with its own name, numbers and emails',
      (tester) async {
    await startWithEmptyAddressBook(tester);
    await seed(kRealContacts);
    // Deleted in another account: until a sync adapter removes it, its raw
    // contact stays, marked as deleted (and out of every contact). It isn't
    // listed.
    final other = await seed(
        [(first: 'Olga', last: 'Other', phone: '+15555550105', email: null)],
        account: kOtherAccount);
    await FlutterContacts.deleteAll(other.keys.toList());
    // Merged by Android: the same words, and the same number.
    for (final (first, last) in [('Zena', 'Zen'), ('Zen', 'Zena')]) {
      await FlutterContacts.create(Contact(
        name: Name(first: first, last: last),
        phones: const [Phone(number: '+447700900010')],
        emails: [Email(address: '$first.$last@example.com')],
      ));
    }

    const gateway = FlutterContactsGateway();
    final read = await gateway.getAll();
    final listed = await readAddressBook();
    expect({for (final c in read) c.id: c.rawContactIds.toSet()},
        {for (final c in listed.values) c.id!: rawIdsOf(c).toSet()});
    final raws = {
      for (final c in read)
        for (final r in c.rawContacts) r.displayName: r,
    };
    expect(raws.keys, unorderedEquals(
        ['Alice Example', 'Zoe Zenith', 'Bob Example', 'Zena Zen', 'Zen Zena']));
    for (final (name, phones, emails) in [
      ('Alice Example', ['+15555550103'], ['alice@example.org']),
      ('Zoe Zenith', ['+15555550102'], <String>[]),
      ('Bob Example', <String>[], ['bob@example.org']),
      ('Zena Zen', ['+447700900010'], ['Zena.Zen@example.com']),
      ('Zen Zena', ['+447700900010'], ['Zen.Zena@example.com']),
    ]) {
      expect(raws[name]!.phones, phones, reason: name);
      expect(raws[name]!.emails, emails, reason: name);
    }

    // Only the contacts asked for, their raw contacts in the order of their
    // IDs.
    final pair = read.singleWhere((c) => c.rawContacts.length == 2);
    final [asked] = await gateway.getAll(ids: [pair.id]);
    expect(asked.rawContactIds,
        [...pair.rawContactIds]..sort((a, b) => int.parse(a) - int.parse(b)));
    expect(await gateway.getAll(ids: []), isEmpty);
    expect(await gateway.getAll(ids: ['999999']), isEmpty);
  });

  testWidgets("C15, C17: the app's reader reads, and its delete deletes, "
      'over 900 contacts at once, in batches', (tester) async {
    await startWithEmptyAddressBook(tester);
    const n = 950;
    final ids = await FlutterContacts.createAll([
      for (var i = 0; i < n; i++)
        Contact(
          name: Name(first: 'Batch', last: 'B$i'),
          phones: [Phone(number: '+1555555${i.toString().padLeft(4, '0')}')],
        ),
    ]);
    expect(ids.toSet(), hasLength(n));

    const gateway = FlutterContactsGateway();
    final all = await gateway.getAll();
    final asked = await gateway.getAll(ids: ids);
    String describeRead(List<StoredContact> contacts) => [
          for (final c in contacts)
            for (final r in c.rawContacts)
              '${c.id} ${r.id} ${r.displayName} ${r.phones}',
        ].join('\n');
    expect(all, hasLength(n));
    expect(describeRead(asked), describeRead(all));
    expect(all.every((c) => c.rawContacts.single.phones.length == 1), isTrue);

    await gateway.deleteRawContacts([for (final c in all) ...c.rawContactIds]);
    expect(await gateway.getAll(), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));

  testWidgets('C15: Create records, and Delete removes, fakes that Android '
      'merged with each other', (tester) async {
    await startWithEmptyAddressBook(tester);
    // With no n in the template, every fake gets the same number. So the
    // fakes "Zena Zen" and "Zen Zena" share a number, and Android merges
    // them (see the test before).
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(SettingsStore.kLastNamesKey, 'Zen, Zena');
    await prefs.setString(SettingsStore.kFirstNamesKey, 'Zen, Zena');
    await prefs.setString(SettingsStore.kPhoneTemplateKey, '+447700900123');
    const fakes = {
      'Zen Zen': ('+447700900123', 'Zen.Zen@example.com'),
      'Zena Zen': ('+447700900123', 'Zena.Zen@example.com'),
      'Zen Zena': ('+447700900123', 'Zen.Zena@example.com'),
      'Zena Zena': ('+447700900123', 'Zena.Zena@example.com'),
    };
    final real = await seed(kRealContacts);
    await launchApp(tester);

    expect(
        await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 4 fake contacts?'),
        'Created 4 fake contacts.');
    final book = await readAddressBook();
    expectUnchanged(book, real);
    final created = [
      for (final c in book.values)
        if (!real.containsKey(c.id)) c,
    ];
    final merged = created.where((c) => rawIdsOf(c).length > 1).toList();
    expect(merged, hasLength(1),
        reason: 'Android should have merged "Zena Zen" and "Zen Zena": '
            '${describeAll(book)}');
    expect(emailsOf(merged.single),
        unorderedEquals(['Zena.Zen@example.com', 'Zen.Zena@example.com']));
    expect(created, hasLength(3));

    // Each raw contact is recorded with its own fake's details (each fake
    // has its own email address, which tells them apart).
    final ledger = await storedLedger();
    expect(ledger.keys,
        unorderedEquals([for (final c in created) ...rawIdsOf(c)]));
    for (final c in created) {
      for (final email in c.emails) {
        final name = fakes.entries
            .singleWhere((f) => f.value.$2 == email.address)
            .key;
        expect(ledger[email.metadata!.rawContactId], {
          'name': name,
          'phone': fakes[name]!.$1,
          'email': fakes[name]!.$2,
        });
      }
    }
    await expectStatus(tester, '4 fake contacts on this phone.');

    expect(
        await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 4 fake contacts?'),
        'Deleted 4 fake contacts.');
    await expectStatus(tester, 'No fake contacts on this phone.');
    expect(describeAll(await readAddressBook()), describeAll(real));
    expect(await storedLedger(), isEmpty);
  });

  testWidgets('C16: fakes with Chinese, Japanese or Korean names, which '
      'Android shows family name first with no space, are recorded, '
      'recognised and deleted', (tester) async {
    await startWithEmptyAddressBook(tester);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(SettingsStore.kLastNamesKey, '王, 山田');
    await prefs.setString(SettingsStore.kFirstNamesKey, '伟, 太郎');
    final real = await seed(kRealContacts);
    await launchApp(tester);

    expect(
        await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 4 fake contacts?'),
        'Created 4 fake contacts.');
    final book = await readAddressBook();
    expectUnchanged(book, real);
    final created = [
      for (final c in book.values)
        if (!real.containsKey(c.id)) c,
    ];
    // What this test is about: the display name is not "first last".
    expect(created.map((c) => c.displayName),
        unorderedEquals(['王伟', '王太郎', '山田伟', '山田太郎']));

    // The ledger records the names the app created them with.
    final ledger = await storedLedger();
    expect(ledger.keys,
        unorderedEquals([for (final c in created) ...rawIdsOf(c)]));
    expect([for (final e in ledger.values) (e as Map)['name']],
        unorderedEquals(['伟 王', '太郎 王', '伟 山田', '太郎 山田']));
    await expectStatus(tester, '4 fake contacts on this phone.');

    // A second Create knows them, and so does the status line after a
    // restart (which reads the address book afresh).
    expect(await tapAndWaitForResult(tester, kCreate),
        'Nothing to create. 4 fake contacts already exist.');
    expect(describeAll(await readAddressBook()), describeAll(book));
    expect(await storedLedger(), ledger);

    expect(
        await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 4 fake contacts?'),
        'Deleted 4 fake contacts.');
    await expectStatus(tester, 'No fake contacts on this phone.');
    expect(describeAll(await readAddressBook()), describeAll(real));
    expect(await storedLedger(), isEmpty);
  });

  testWidgets('U6: a Create or Delete that stops partway says how far it '
      'got, and trying again does the rest', (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    final gateway = StopsPartway(2);
    await launchApp(tester, contacts: gateway);

    expect(
        await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 4 fake contacts?'),
        'Created 2 of 4 fake contacts, then something went wrong. Try again '
        'to create the rest.');
    // The two it created were found and recorded, so they are counted.
    await expectStatus(tester, '2 fake contacts on this phone.');
    var book = await readAddressBook();
    expect(book, hasLength(real.length + 2));
    expectUnchanged(book, real);
    expect((await storedLedger()).keys, unorderedEquals([
      for (final c in book.values)
        if (!real.containsKey(c.id)) ...rawIdsOf(c),
    ]));
    // The two it didn't find stay pending, in case that read was wrong (U8).
    expect(await storedPending(), isNotNull);

    gateway.stop = false;
    expect(
        await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 2 fake contacts?'),
        'Created 2 fake contacts. 2 already existed.');
    await expectStatus(tester, '4 fake contacts on this phone.');

    gateway.stop = true;
    expect(
        await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 4 fake contacts?'),
        'Deleted 2 of 4 fake contacts, then something went wrong. Try again '
        'to delete the rest.');
    await expectStatus(tester, '2 fake contacts on this phone.');
    book = await readAddressBook();
    expect(book, hasLength(real.length + 2));
    expectUnchanged(book, real);
    // The ledger is left as it was; entries for the deleted ones do no harm.
    expect(await storedLedger(), hasLength(4));

    gateway.stop = false;
    expect(
        await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 2 fake contacts?'),
        'Deleted 2 fake contacts.');
    await expectStatus(tester, 'No fake contacts on this phone.');
    expect(describeAll(await readAddressBook()), describeAll(real));
    expect(await storedLedger(), isEmpty);
  });

  testWidgets('U8: Create and Delete in chunks show progress and can be '
      'stopped', (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    await launchApp(tester,
        contacts: const SlowCreate(), createChunkSize: 1, deleteChunkSize: 1);

    // Stop while the first chunk runs: it stops after that one.
    await tapAndConfirm(tester, kCreate, 'Create 4 fake contacts?');
    await pumpUntil(tester, () => progressText(tester) == 'Created 0 of 4',
        'progress');
    await tester.tap(find.widgetWithText(OutlinedButton, 'Stop'));
    expect(await waitForResult(tester, 'Create'),
        'Stopped after creating 1 of 4 fake contacts.');
    await expectStatus(tester, '1 fake contact on this phone.');
    expect(await storedLedger(), hasLength(1));
    expect(await readAddressBook(), hasLength(real.length + 1));

    // The rest, then Delete in chunks.
    expect(
        await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 3 fake contacts?'),
        'Created 3 fake contacts. 1 already existed.');
    expect(
        await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 4 fake contacts?'),
        'Deleted 4 fake contacts.');
    await expectStatus(tester, 'No fake contacts on this phone.');
    expect(describeAll(await readAddressBook()), describeAll(real));
    expect(await storedLedger(), isEmpty);
  });

  testWidgets('U8: after the app is killed during a Create, Delete removes '
      'everything it made', (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    await launchApp(tester,
        contacts: HangsAfterCreating(1), createChunkSize: 2);
    await tapAndConfirm(tester, kCreate, 'Create 4 fake contacts?');
    await pumpUntil(tester, () => progressText(tester) == 'Created 2 of 4',
        'the first chunk');
    // The second chunk is created, but the app never hears back.
    await pumpUntil(
        tester,
        () => false,
        'nothing',
        timeout: const Duration(seconds: 3),
        failOnTimeout: false);
    expect(await readAddressBook(), hasLength(real.length + 4));
    expect(await storedLedger(), hasLength(2));
    expect(await storedPending(), isNotNull);

    // A new start of the app.
    await tester.pumpWidget(const SizedBox.shrink());
    await launchApp(tester);
    await expectStatus(tester, '4 fake contacts on this phone.');
    expect(
        await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 4 fake contacts?'),
        'Deleted 4 fake contacts.');
    expect(describeAll(await readAddressBook()), describeAll(real));
    expect(await storedLedger(), isEmpty);
    expect(await storedPending(), isNull);
  });

  testWidgets('U7: all by keyboard, the focus comes back to the button '
      'after the dialog and the result, which stays under the buttons',
      (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    await launchApp(tester);
    await expectStatus(tester, 'No fake contacts on this phone.');

    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    /// Tabs until the button labelled [label] has the focus.
    Future<void> tabTo(String label) async {
      for (var i = 0; i < 12 && focusedButton() != label; i++) {
        await press(LogicalKeyboardKey.tab);
      }
      expect(focusedButton(), label);
    }

    for (final (button, title, answer, result) in [
      (kCreate, 'Create 4 fake contacts?', 'Create', 'Created 4 fake contacts.'),
      (kDelete, 'Delete 4 fake contacts?', 'Delete', 'Deleted 4 fake contacts.'),
    ]) {
      await tabTo(button);
      await press(LogicalKeyboardKey.enter);
      await pumpUntil(tester, () => find.byType(AlertDialog).evaluate().isNotEmpty,
          'dialog of "$button"');
      expectDialog(tester, title);
      // The dialog has the focus: Tab reaches its buttons.
      await tabTo(answer);
      await press(LogicalKeyboardKey.enter);
      expect(await waitForResult(tester, button), result);
      await pumpUntil(tester, () => focusedButton() == button,
          'focus back on "$button"');
    }
    // The last result stays (a snack bar used to go after 4 s, or 10 s).
    await tester.pump(const Duration(seconds: 11));
    expect(tester.widget<Text>(resultFinder).data, 'Deleted 4 fake contacts.');
    expect(describeAll(await readAddressBook()), describeAll(real));
  });

  testWidgets('U12: with only the arrow keys and the centre button (the keys '
      'a D-pad sends), the focus goes through the fields to the buttons and '
      'back',
      (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    await launchApp(tester);
    await expectStatus(tester, 'No fake contacts on this phone.');
    // Into the app (a D-pad's first press focuses something), then up to
    // the menu, which is at the top.
    await pressAll(tester, LogicalKeyboardKey.arrowDown, 1);
    for (var i = 0; i < 8 && focusedPlace(tester) != 'menu'; i++) {
      await pressAll(tester, LogicalKeyboardKey.arrowUp, 1);
    }
    expect(focusedPlace(tester), 'menu');
    expect(await pressAll(tester, LogicalKeyboardKey.arrowDown, 5),
        [...kFieldKeys, kCreate]);
    // The centre button presses Create; in the dialog, Right to its Create
    // button (after Cancel) and the centre button confirm.
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await pumpUntil(tester, () => find.byType(AlertDialog).evaluate().isNotEmpty,
        'dialog of "$kCreate"');
    expectDialog(tester, 'Create 4 fake contacts?');
    for (var i = 0; i < 4 && focusedButton() != 'Create'; i++) {
      await pressAll(tester, LogicalKeyboardKey.arrowRight, 1);
    }
    expect(focusedButton(), 'Create');
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    expect(await waitForResult(tester, kCreate), 'Created 4 fake contacts.');
    await pumpUntil(
        tester, () => focusedPlace(tester) == kCreate, 'focus back on Create');

    // Back up: each field's caret to the start of its line first.
    expect(await pressAll(tester, LogicalKeyboardKey.arrowUp, 9), [
      for (final key in kFieldKeys.reversed) ...[key, key],
      'menu',
    ]);
    // Nothing was typed on the way.
    expect([
      for (final key in kFieldKeys)
        tester.widget<TextField>(find.byKey(Key(key))).controller!.text,
    ], kSettings.values);
    final book = await readAddressBook();
    expect(
        book.values.where((c) => !real.containsKey(c.id)).map((c) => c.displayName),
        unorderedEquals(kFakes.keys));
    expectUnchanged(book, real);

    await tapAndWaitForResult(tester, kDelete,
        confirm: 'Delete 4 fake contacts?');
    expect(describeAll(await readAddressBook()), describeAll(real));
  });

  testWidgets('U9: Reset to defaults puts the settings back and saves them; '
      'the fakes made before stay recorded, and Delete removes them',
      (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    await launchApp(tester);
    expect(
        await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 4 fake contacts?'),
        'Created 4 fake contacts.');
    final ledger = await storedLedger();
    await expectStatus(tester, '4 fake contacts on this phone.');

    await tester.tap(find.byKey(const Key('Menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('Reset')));
    await tester.pumpAndSettle();
    expectDialog(tester, 'Reset to defaults?');
    await tester.tap(dialogButton('Reset'));
    // The message itself: until the next frame, Create's result is still
    // on screen.
    await pumpUntil(
        tester,
        () => resultText(tester) == 'Names and templates reset to the defaults.',
        'the reset message');
    await tester.pumpAndSettle();

    // On disk, not only in the plugin's memory.
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect({for (final key in kSettings.keys) key: prefs.getString(key)}, {
      SettingsStore.kLastNamesKey: kDefaultLastNames,
      SettingsStore.kFirstNamesKey: kDefaultFirstNames,
      SettingsStore.kPhoneTemplateKey: kDefaultPhoneTemplate,
      SettingsStore.kEmailTemplateKey: kDefaultEmailTemplate,
    });
    expect(await storedLedger(), ledger);
    await expectStatus(tester, '4 fake contacts on this phone.');

    expect(
        await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 4 fake contacts?'),
        'Deleted 4 fake contacts.');
    expect(describeAll(await readAddressBook()), describeAll(real));
  });

  testWidgets('U13: the result of a quick Create and Delete waits for the '
      'dialog to go, so TalkBack reads it out', (tester) async {
    await startWithEmptyAddressBook(tester);
    final real = await seed(kRealContacts);
    await launchApp(tester);
    await expectStatus(tester, 'No fake contacts on this phone.');
    final heard = LiveRegionAnnouncements(tester);
    await tester.pump();

    for (final (label, title, result) in [
      (kCreate, 'Create 4 fake contacts?', 'Created 4 fake contacts.'),
      (kDelete, 'Delete 4 fake contacts?', 'Deleted 4 fake contacts.'),
    ]) {
      await tapAndConfirm(tester, label, title);
      // With the real contacts provider, done before the dialog has gone;
      // the result must wait. (Checked often: the dialog closes in 0.15 s.)
      final deadline = DateTime.now().add(kActionTimeout);
      while (find.byType(AlertDialog).evaluate().isNotEmpty) {
        expect(resultFinder, findsNothing, reason: label);
        expect(DateTime.now().isBefore(deadline), isTrue,
            reason: 'dialog of "$label" gone');
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(await waitForResult(tester, label), result);
    }
    expect(heard.texts, ['Created 4 fake contacts.', 'Deleted 4 fake contacts.']);
    expect(heard.missed, isEmpty);
    heard.dispose();
    expect(describeAll(await readAddressBook()), describeAll(real));
  });

  testWidgets("U9: About shows the version, and its licence page lists the "
      "app's own licence among the packages' (the real list, from the "
      "build)", (tester) async {
    await startWithEmptyAddressBook(tester);
    await launchApp(tester);
    await tester.tap(find.byKey(const Key('Menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('About')));
    await tester.pumpAndSettle();
    expect(find.text('Version $kAppVersion'), findsOneWidget);

    final licenses = find.byKey(const Key('Licenses'));
    await tester.scrollUntilVisible(licenses, 300,
        scrollable: find.byType(Scrollable).last);
    await tester.tap(licenses);
    // The list is read from the build's own notices, in the background.
    await pumpUntil(
        tester,
        () =>
            find.byType(LicensePage).evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
        'the list of licences');
    await tester.pumpAndSettle();
    final app = find.text(kLicensePackage);
    await tester.scrollUntilVisible(app, 300,
        scrollable: find.byType(Scrollable).last);
    await tester.tap(app);
    await tester.pumpAndSettle();
    expect(find.text('Copyright (c) 2021 Bill Dietrich'), findsOneWidget);
    expect(find.text('Copyright (c) 2026 thefanciestturtle'), findsOneWidget);

    // Back to the app's page (how many pages that takes depends on the
    // licence page's layout, which on a wide screen is one page).
    // (About is offstage while the licence pages cover it.)
    final about = find.byType(AboutPage, skipOffstage: false);
    for (var i = 0; i < 4 && about.evaluate().isNotEmpty; i++) {
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    }
    expect(about, findsNothing);
    expect(find.text('Create Fake Contacts'), findsOneWidget);
  });

  testWidgets("U11: a fake of version 2.0.2 whose ledger is lost isn't made "
      'again; outside the UK drama range, the phone field notes that the '
      'numbers may be real', (tester) async {
    await startWithEmptyAddressBook(tester);
    // "Zoe Zen" as version 2.0.2 made it, with the number worked out from
    // the last name, and its ledger lost.
    final old = await seed([
      (first: 'Zoe', last: 'Zen', phone: '+447700900010',
          email: 'Zoe.Zen@example.com'),
    ]);
    final real = {...await seed(kRealContacts), ...old};
    await launchApp(tester);
    await expectStatus(tester, 'No fake contacts on this phone.');

    expect(
        await tapAndWaitForResult(tester, kCreate,
            confirm: 'Create 3 fake contacts?'),
        'Created 3 fake contacts. 1 already existed.');
    await expectStatus(tester, '3 fake contacts on this phone.');
    final book = await readAddressBook();
    expectUnchanged(book, real);
    final created = [
      for (final c in book.values)
        if (!real.containsKey(c.id)) c,
    ];
    expect(created.map((c) => c.displayName),
        unorderedEquals(['Zach Zen', 'Zoe Zima', 'Zach Zima']));
    final numbers = [for (final c in created) ...phonesOf(c)];
    expect(numbers, everyElement(kDramaRange));
    expect(numbers.toSet(), hasLength(3));
    // Only those it made are recorded, so Delete leaves the old one alone.
    expect((await storedLedger()).keys,
        unorderedEquals([for (final c in created) ...rawIdsOf(c)]));

    const someReal = 'Some of these numbers may belong to real people.';
    final phoneField = find.byKey(const Key('PhoneNumberTemplate'));
    expect(find.text(someReal), findsNothing);
    await tester.enterText(phoneField, '+1 555 01nn');
    await tester.pumpAndSettle();
    expect(find.text(someReal), findsOneWidget);
    await tester.enterText(phoneField, '+44 7700 900nnn');
    await tester.pumpAndSettle();
    expect(find.text(someReal), findsNothing);

    expect(
        await tapAndWaitForResult(tester, kDelete,
            confirm: 'Delete 3 fake contacts?'),
        'Deleted 3 fake contacts.');
    expect(describeAll(await readAddressBook()), describeAll(real));
  });

  testWidgets('S1: a ledger whose raw IDs point at real contacts deletes '
      'nothing', (tester) async {
    await startWithEmptyAddressBook(tester);
    // The details a fake "Zoe Zen" could have.
    const fakePhone = '+447700900010', fakeEmail = 'Zoe.Zen@example.com';
    final real = await seed([
      ...kRealContacts,
      // Two of a fake's name: one with another number, one with exactly
      // the fake's details.
      (first: 'Zoe', last: 'Zen', phone: '+15555550101', email: null),
      (first: 'Zoe', last: 'Zen', phone: fakePhone, email: fakeEmail),
    ]);
    Contact seeded(String name, [String? phone]) =>
        real.values.firstWhere((c) =>
            c.displayName == name &&
            (phone == null || c.phones.any((p) => p.number == phone)));
    String rawIdOf(String name, [String? phone]) =>
        rawIdsOf(seeded(name, phone)).single;
    // As if the ledger came from another phone, where these raw IDs were
    // fakes. The last entry has only a name, as early test builds stored
    // them: it can't be checked, so it is dropped when read, and that Zoe
    // Zen is left alone although it has exactly a fake's details.
    final ledger = {
      rawIdOf('Alice Example'): {
        'name': 'Zoe Zen',
        'phone': '+447700900010',
        'email': 'Zoe.Zen@example.com',
      },
      rawIdOf('Bob Example'): {
        'name': 'Zach Zen',
        'phone': '+447700900010',
        'email': 'Zach.Zen@example.com',
      },
      rawIdOf('Zoe Zen', '+15555550101'): {
        'name': 'Zoe Zen',
        'phone': fakePhone,
        'email': fakeEmail,
      },
      rawIdOf('Zoe Zen', fakePhone): 'Zoe Zen',
    };
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kLedgerPrefsKey, jsonEncode(ledger));
    await launchApp(tester);
    // None of them counts: three contacts no longer match their entries,
    // and the name-only entry isn't read at all.
    await expectStatus(tester, 'No fake contacts this app can delete.');
    // Counting changed nothing.
    expect(await storedLedger(), ledger);

    // Nothing to delete, so no dialog.
    expect(await tapAndWaitForResult(tester, kDelete),
        "No fake contacts to delete. 3 no longer match what this app created "
        "(edited, or the app's records came from another phone) and were left "
        "alone.");

    expect(describeAll(await readAddressBook()), describeAll(real));
    // Delete itself didn't run, and its preview had nothing to record, so
    // nothing was saved.
    expect(await storedLedger(), ledger);
  });
}

/// Checks the address book is empty, then sets up the app's settings and an
/// empty ledger. Once the test is over, deletes every contact and clears the
/// app's data again.
///
/// Refusing to start on a non-empty address book means the clean-up only
/// ever deletes contacts this test made.
Future<void> startWithEmptyAddressBook(WidgetTester tester) async {
  final existing = await FlutterContacts.getAll();
  expect(existing, isEmpty,
      reason: 'These tests need an empty address book (run them on an '
          'emulator via tool/integration_test.sh --wipe-contacts). Found '
          '${existing.length} contact(s).');

  final prefs = await SharedPreferences.getInstance();
  addTearDown(() async {
    // Unmount the app first, so it can't save anything after the clean-up.
    await tester.pumpWidget(const SizedBox.shrink());
    final left = await FlutterContacts.getAll();
    await FlutterContacts.deleteAll([for (final c in left) c.id!]);
    await prefs.clear();
    expect(await FlutterContacts.getAll(), isEmpty,
        reason: 'clean-up left contacts behind');
  });

  await prefs.clear();
  for (final MapEntry(:key, :value) in kSettings.entries) {
    await prefs.setString(key, value);
  }
}

/// Adds [contacts] to the address book (stored on the device, unless an
/// [account] is given) and returns them as stored, by contact ID.
Future<Map<String, Contact>> seed(List<RealContact> contacts,
    {Account? account}) async {
  final ids = await FlutterContacts.createAll([
    for (final c in contacts)
      Contact(
        name: Name(first: c.first, last: c.last),
        phones: [if (c.phone != null) Phone(number: c.phone!)],
        emails: [if (c.email != null) Email(address: c.email!)],
      ),
  ], account: account);
  final book = await readAddressBook();
  final seeded = {for (final id in ids) id: book[id]!};
  for (final c in seeded.values) {
    expect(rawIdsOf(c), hasLength(1),
        reason: 'each seeded contact should be on its own: $c');
  }
  return seeded;
}

/// Starts the app, with the device's address book unless [contacts] is
/// given.
Future<void> launchApp(WidgetTester tester,
    {FlutterContactsGateway contacts = const FlutterContactsGateway(),
    int createChunkSize = kCreateChunkSize,
    int deleteChunkSize = kDeleteChunkSize}) async {
  await tester.pumpWidget(MyApp(
      contacts: contacts,
      createChunkSize: createChunkSize,
      deleteChunkSize: deleteChunkSize));
  // The buttons are enabled once the settings are loaded.
  await pumpUntil(tester, () => appIdle(tester), 'settings loaded');
}

/// Whether the app is ready for a tap: the settings are loaded and no
/// Create or Delete is running. (Delete, not Create: Create is also disabled
/// while a name list is empty.)
bool appIdle(WidgetTester tester) {
  final button = find.byKey(const Key('Delete'));
  return button.evaluate().isNotEmpty &&
      tester.widget<OutlinedButton>(button).enabled;
}

bool createButtonEnabled(WidgetTester tester) {
  final button = find.byKey(const Key('Create'));
  return button.evaluate().isNotEmpty &&
      tester.widget<FilledButton>(button).enabled;
}

/// The result under the buttons, if any.
final Finder resultFinder = find.byKey(const Key('Result'));

/// The result under the buttons, or null if there is none.
String? resultText(WidgetTester tester) => resultFinder.evaluate().isEmpty
    ? null
    : tester.widget<Text>(resultFinder).data;

/// Taps the button labelled [label] and returns the text of the result
/// under the buttons. The app talks to the real contacts provider, so this
/// waits in real time rather than relying on pumpAndSettle.
///
/// If [confirm] is given, expects the dialog that asks to go ahead, with
/// that title, and confirms it. Otherwise expects the result without a
/// dialog.
Future<String> tapAndWaitForResult(WidgetTester tester, String label,
    {String? confirm}) async {
  await tapAndWaitForAnswer(tester, label);
  if (confirm != null) {
    expectDialog(tester, confirm);
    await tester.tap(dialogButton(label.split(' ').first));
  } else {
    expect(find.byType(AlertDialog), findsNothing,
        reason: '"$label" should not ask here');
  }
  return waitForResult(tester, label);
}

/// Taps the button labelled [label], expects the dialog that asks to go
/// ahead, with the title [title], and confirms it; then returns at once,
/// without waiting for the result (see [waitForResult]).
Future<void> tapAndConfirm(
    WidgetTester tester, String label, String title) async {
  await tapAndWaitForAnswer(tester, label);
  expectDialog(tester, title);
  await tester.tap(dialogButton(label.split(' ').first));
  await tester.pump();
}

/// Waits for the result of [label] under the buttons and returns its text.
/// The app talks to the real contacts provider, so this waits in real time
/// rather than relying on pumpAndSettle. (The result stays until the next
/// Create or Delete starts, which clears it.)
Future<String> waitForResult(WidgetTester tester, String label) async {
  await pumpUntil(tester, () => resultFinder.evaluate().isNotEmpty,
      'result of "$label"');
  final text = tester.widget<Text>(resultFinder).data!;
  await pumpUntil(tester, () => appIdle(tester), 'app idle');
  await tester.pumpAndSettle();
  return text;
}

/// The progress shown under the buttons, or null.
String? progressText(WidgetTester tester) {
  final found = find.byKey(const Key('Progress'));
  return found.evaluate().isEmpty ? null : tester.widget<Text>(found).data;
}

/// Waits until the status line says [text].
Future<void> expectStatus(WidgetTester tester, String text) async {
  String? status() {
    final found = find.byKey(const Key('Status'));
    return found.evaluate().isEmpty ? null : tester.widget<Text>(found).data;
  }

  await pumpUntil(tester, () => status() == text, 'status line "$text"');
}

/// Taps the button labelled [label], expects the dialog that asks to go
/// ahead, with the title [title] (and text containing [body], if given),
/// and taps Cancel.
Future<void> tapAndCancel(WidgetTester tester, String label, String title,
    {String? body}) async {
  await tapAndWaitForAnswer(tester, label);
  expectDialog(tester, title);
  if (body != null) {
    expect(
        find.descendant(
            of: find.byType(AlertDialog), matching: find.textContaining(body)),
        findsOneWidget);
  }
  await tester.tap(dialogButton('Cancel'));
  await pumpUntil(tester, () => find.byType(AlertDialog).evaluate().isEmpty,
      'dialog closed');
  await pumpUntil(tester, () => appIdle(tester), 'app idle');
  await tester.pumpAndSettle();
  expect(resultFinder, findsNothing);
}

/// Taps the button labelled [label] and waits until the app either asks to
/// go ahead or shows a result.
Future<void> tapAndWaitForAnswer(WidgetTester tester, String label) async {
  final button = find.text(label);
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pump();
  // The earlier result is cleared at once (else it would end the wait
  // below too early).
  expect(resultFinder, findsNothing);
  await pumpUntil(
      tester,
      () =>
          find.byType(AlertDialog).evaluate().isNotEmpty ||
          resultFinder.evaluate().isNotEmpty,
      'answer to "$label"');
  await tester.pumpAndSettle();
}

void expectDialog(WidgetTester tester, String title) {
  expect(find.byType(AlertDialog), findsOneWidget,
      reason: 'expected the dialog "$title"');
  expect(
      find.descendant(of: find.byType(AlertDialog), matching: find.text(title)),
      findsOneWidget);
}

Finder dialogButton(String label) => find.descendant(
    of: find.byType(AlertDialog), matching: find.widgetWithText(TextButton, label));

/// Pumps until [condition] holds. After [timeout], fails, or with
/// [failOnTimeout] false just returns.
Future<void> pumpUntil(
    WidgetTester tester, bool Function() condition, String what,
    {Duration timeout = kActionTimeout, bool failOnTimeout = true}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      if (!failOnTimeout) return;
      fail('Timed out after $timeout waiting for: $what');
    }
    // In an integration test this waits in real time.
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// Every contact in the address book, by contact ID.
Future<Map<String, Contact>> readAddressBook() async {
  final contacts = await FlutterContacts.getAll(properties: {
    ContactProperty.identifiers,
    ContactProperty.name,
    ContactProperty.phone,
    ContactProperty.email,
  });
  return {for (final c in contacts) c.id!: c};
}

/// The ledger the app stored, decoded from JSON, without the pending
/// record of a Create (see [storedPending]).
Future<Map<String, Object?>> storedLedger() async =>
    {...await _storedJson()}..remove(kPendingCreateKey);

/// The pending record of a Create stored with the ledger, or null.
Future<Object?> storedPending() async => (await _storedJson())[kPendingCreateKey];

Future<Map<String, Object?>> _storedJson() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final json = prefs.getString(kLedgerPrefsKey);
  return json == null ? {} : (jsonDecode(json) as Map<String, Object?>);
}

List<String> rawIdsOf(Contact c) => [
      for (final r in c.android?.identifiers?.rawContacts ?? const <RawContact>[])
        if (r.rawContactId != null) r.rawContactId!,
    ];

/// The contact that [rawId] is part of.
Contact contactWithRawId(Map<String, Contact> book, String rawId) =>
    book.values.firstWhere((c) => rawIdsOf(c).contains(rawId),
        orElse: () => fail('No contact has raw contact $rawId'));

List<String> phonesOf(Contact c) => [for (final p in c.phones) p.number];

List<String> emailsOf(Contact c) => [for (final e in c.emails) e.address];

/// A contact's name, details and raw contacts, for comparing snapshots.
String describe(Contact c) => [
      c.displayName,
      (phonesOf(c)..sort()).join(','),
      (emailsOf(c)..sort()).join(','),
      (rawIdsOf(c)..sort()).join(','),
    ].join(' | ');

Map<String, String> describeAll(Map<String, Contact> book) =>
    {for (final MapEntry(:key, :value) in book.entries) key: describe(value)};

/// Checks each contact in [before] is still in [book], unchanged.
void expectUnchanged(Map<String, Contact> book, Map<String, Contact> before) {
  for (final MapEntry(key: id, value: contact) in before.entries) {
    expect(book[id], isNotNull, reason: '${contact.displayName} was deleted');
    expect(describe(book[id]!), describe(contact));
  }
}
