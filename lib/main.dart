import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

const String kSecret = 'COOP_SECRET_2026';
const String kResetPin = '1234';
const String kDisclaimer =
    'अन्तिम हिसाब सहकारीको मुख्य खाता अनुसार मान्य हुनेछ (Main cooperative ledger is final).';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const PassbookApp());
}

// ───────────────────────── QR parsing & verification ─────────────────────────

class QrData {
  final String type, txnId, acNo, amountStr, balanceStr, date, hash;
  QrData(this.type, this.txnId, this.acNo, this.amountStr, this.balanceStr,
      this.date, this.hash);
  double get amount => double.parse(amountStr);
  double get balance => double.parse(balanceStr);
}

/// Hash input: TYPE|TXN_ID|AC_NO|AMOUNT|NEW_BALANCE|DATE|COOP_SECRET_2026
/// (lowercase hex SHA-256). The collector app must generate it the same way.
String signQr(String type, String txn, String ac, String amt, String bal,
    String date) {
  return sha256
      .convert(utf8.encode('$type|$txn|$ac|$amt|$bal|$date|$kSecret'))
      .toString();
}

/// Returns QrData, or throws a String message describing the problem.
QrData parseQr(String raw) {
  final parts = raw.trim().split('|');
  if (parts.length != 8 || parts[0] != 'LUNIVA') {
    throw 'यो मान्य QR होइन (Not a valid cooperative QR).';
  }
  final type = parts[1];
  if (type != 'ADD' && type != 'DEL') {
    throw 'अज्ञात QR प्रकार (Unknown QR type).';
  }
  if (double.tryParse(parts[4]) == null || double.tryParse(parts[5]) == null) {
    throw 'QR मा रकम गलत छ (Invalid amount in QR).';
  }
  final expected =
      signQr(type, parts[2], parts[3], parts[4], parts[5], parts[6]);
  if (expected != parts[7].trim().toLowerCase()) {
    throw 'नक्कली वा बिग्रिएको QR (Fake or tampered QR rejected).';
  }
  return QrData(type, parts[2], parts[3], parts[4], parts[5], parts[6], parts[7]);
}

String fmt(double v) =>
    v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2);

// ───────────────────────────── SQLite helper ─────────────────────────────

class Txn {
  final String txnId, date, status;
  final double amount, balance;
  Txn(this.txnId, this.date, this.status, this.amount, this.balance);
}

class Db {
  static Database? _db;

  static Future<Database> get db async {
    if (_db != null) return _db!;
    final path = p.join(await getDatabasesPath(), 'passbook.db');
    _db = await openDatabase(path, version: 1, onCreate: (d, v) async {
      await d.execute('''CREATE TABLE txns(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        txn_id TEXT UNIQUE NOT NULL,
        date TEXT NOT NULL,
        amount REAL NOT NULL,
        balance REAL NOT NULL,
        status TEXT NOT NULL)''');
    });
    return _db!;
  }

  static Future<List<Txn>> all() async {
    final d = await db;
    final rows = await d.query('txns', orderBy: 'id ASC');
    return rows
        .map((r) => Txn(r['txn_id'] as String, r['date'] as String,
            r['status'] as String, (r['amount'] as num).toDouble(),
            (r['balance'] as num).toDouble()))
        .toList();
  }

  static Future<Map<String, Object?>?> find(String txnId) async {
    final d = await db;
    final r = await d.query('txns', where: 'txn_id = ?', whereArgs: [txnId]);
    return r.isEmpty ? null : r.first;
  }

  static Future<void> addDeposit(QrData q) async {
    final d = await db;
    await d.insert('txns', {
      'txn_id': q.txnId,
      'date': q.date,
      'amount': q.amount,
      'balance': q.balance,
      'status': 'ACCEPTED',
    });
  }

  static Future<void> cancel(String txnId) async {
    final d = await db;
    await d.update('txns', {'status': 'CANCELLED'},
        where: 'txn_id = ?', whereArgs: [txnId]);
  }

  static Future<void> wipe() async {
    final d = await db;
    await d.delete('txns');
  }
}

// ───────────────────────────── TTS helper ─────────────────────────────

class Voice {
  static final FlutterTts _tts = FlutterTts();
  static bool _ready = false;

  static Future<void> _init() async {
    if (_ready) return;
    for (final lang in ['ne-NP', 'hi-IN', 'en-IN']) {
      try {
        final ok = await _tts.isLanguageAvailable(lang);
        if (ok == true || ok == 1) {
          await _tts.setLanguage(lang);
          break;
        }
      } catch (_) {}
    }
    try {
      await _tts.setSpeechRate(0.45);
    } catch (_) {}
    _ready = true;
  }

  static Future<void> speak(String text) async {
    try {
      await _init();
      await _tts.stop();
      await _tts.speak(text);
    } catch (_) {}
  }

  static Future<void> stop() async {
    try {
      await _tts.stop();
    } catch (_) {}
  }
}

// ───────────────────────────── App ─────────────────────────────

class PassbookApp extends StatelessWidget {
  const PassbookApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'm-Passbook',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: const Color(0xFF1B5E20),
      ),
      home: const Gate(),
    );
  }
}

class Gate extends StatefulWidget {
  const Gate({super.key});
  @override
  State<Gate> createState() => _GateState();
}

class _GateState extends State<Gate> {
  SharedPreferences? prefs;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((v) => setState(() => prefs = v));
  }

  @override
  Widget build(BuildContext context) {
    if (prefs == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final has = prefs!.getString('ac') != null;
    return has
        ? HomePage(prefs!, onReset: () => setState(() {}))
        : SetupPage(prefs!, onDone: () => setState(() {}));
  }
}

class SetupPage extends StatefulWidget {
  final SharedPreferences prefs;
  final VoidCallback onDone;
  const SetupPage(this.prefs, {super.key, required this.onDone});
  @override
  State<SetupPage> createState() => _SetupPageState();
}

class _SetupPageState extends State<SetupPage> {
  final name = TextEditingController();
  final ac = TextEditingController();
  final coop = TextEditingController();
  String? err;

  Future<void> save() async {
    if (name.text.trim().isEmpty ||
        ac.text.trim().isEmpty ||
        coop.text.trim().isEmpty) {
      setState(() => err = 'सबै विवरण भर्नुहोस् (Fill all fields).');
      return;
    }
    await widget.prefs.setString('name', name.text.trim());
    await widget.prefs.setString('ac', ac.text.trim());
    await widget.prefs.setString('coop', coop.text.trim());
    await widget.prefs.setDouble('balance', 0);
    widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('सदस्य सेटअप (Member Setup)')),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        const Text(
            'पहिलो पटक मात्र भर्नुहोस्। खाता नम्बर लक हुनेछ।\n(Fill once. Account number will be locked.)',
            style: TextStyle(fontSize: 16)),
        const SizedBox(height: 20),
        TextField(
            controller: name,
            decoration: const InputDecoration(
                labelText: 'सदस्यको नाम (Member Name)',
                border: OutlineInputBorder())),
        const SizedBox(height: 14),
        TextField(
            controller: ac,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
                labelText: 'खाता नम्बर (Account Number)',
                border: OutlineInputBorder())),
        const SizedBox(height: 14),
        TextField(
            controller: coop,
            decoration: const InputDecoration(
                labelText: 'सहकारीको नाम (Cooperative Name)',
                border: OutlineInputBorder())),
        if (err != null)
          Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(err!, style: const TextStyle(color: Colors.red))),
        const SizedBox(height: 24),
        SizedBox(
            height: 54,
            child: FilledButton(
                onPressed: save,
                child: const Text('सुरक्षित गर्नुहोस् (Save)',
                    style: TextStyle(fontSize: 18)))),
      ]),
    );
  }
}

class HomePage extends StatefulWidget {
  final SharedPreferences prefs;
  final VoidCallback onReset;
  const HomePage(this.prefs, {super.key, required this.onReset});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  List<Txn> txns = [];

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    final t = await Db.all();
    if (mounted) setState(() => txns = t);
  }

  double get balance => widget.prefs.getDouble('balance') ?? 0;

  Future<void> scan() async {
    await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => ScanPage(widget.prefs)));
    await load();
  }

  Future<void> resetFlow() async {
    final c = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('PIN चाहिन्छ (Enter PIN)'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text(
              'रिसेट गर्दा प्रोफाइल र सबै पासबुक मेटिन्छ।\n(Reset erases profile and all passbook entries.)'),
          const SizedBox(height: 10),
          TextField(
              controller: c,
              obscureText: true,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(border: OutlineInputBorder())),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('रद्द (Cancel)')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, c.text == kResetPin),
              child: const Text('रिसेट (Reset)')),
        ],
      ),
    );
    if (ok == true) {
      await Db.wipe();
      await widget.prefs.clear();
      widget.onReset();
    } else if (ok == false && c.text.isNotEmpty && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('गलत PIN (Wrong PIN)')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final prefs = widget.prefs;
    return Scaffold(
      appBar: AppBar(
        title: Text(prefs.getString('coop') ?? 'm-Passbook'),
        actions: [
          IconButton(
              tooltip: 'Reset',
              icon: const Icon(Icons.lock_reset),
              onPressed: resetFlow),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: scan,
        icon: const Icon(Icons.qr_code_scanner),
        label: const Text('QR स्क्यान (Scan)'),
      ),
      body: Column(children: [
        Card(
          margin: const EdgeInsets.all(12),
          color: Colors.green.shade50,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(prefs.getString('name') ?? '',
                  style: const TextStyle(
                      fontSize: 20, fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Row(children: [
                const Icon(Icons.lock, size: 16),
                const SizedBox(width: 4),
                Text('खाता नं. (A/C): ${prefs.getString('ac')}',
                    style: const TextStyle(fontSize: 16)),
              ]),
              const SizedBox(height: 10),
              const Text('हालको जम्मा मौज्दात (Current Balance)'),
              Text('रु. ${fmt(balance)}',
                  style: const TextStyle(
                      fontSize: 34,
                      fontWeight: FontWeight.w900,
                      color: Color(0xFF1B5E20))),
              const Divider(),
              const Text(kDisclaimer,
                  style: TextStyle(fontSize: 12, fontStyle: FontStyle.italic)),
            ]),
          ),
        ),
        Expanded(
          child: txns.isEmpty
              ? const Center(
                  child: Text('कुनै कारोबार छैन (No transactions yet)'))
              : ListView.builder(
                  padding: const EdgeInsets.only(bottom: 90),
                  itemCount: txns.length,
                  itemBuilder: (_, i) {
                    final t = txns[txns.length - 1 - i];
                    final cancelled = t.status == 'CANCELLED';
                    final col = cancelled ? Colors.red : Colors.green.shade800;
                    final deco = cancelled
                        ? TextDecoration.lineThrough
                        : TextDecoration.none;
                    return Card(
                      margin: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 4),
                      child: ListTile(
                        title: Text('+Rs. ${fmt(t.amount)}',
                            style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 18,
                                color: col,
                                decoration: deco)),
                        subtitle: Text(
                            '${t.date}  •  ${t.txnId}\n${cancelled ? 'CANCELLED / रद्द' : 'ACCEPTED'}',
                            style: TextStyle(color: col, decoration: deco)),
                        isThreeLine: true,
                        trailing: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              const Text('मौज्दात',
                                  style: TextStyle(fontSize: 11)),
                              Text('Rs. ${fmt(t.balance)}',
                                  style: const TextStyle(
                                      fontWeight: FontWeight.w600)),
                            ]),
                      ),
                    );
                  }),
        ),
      ]),
    );
  }
}

// ───────────────────────────── Scanner ─────────────────────────────

class ScanPage extends StatefulWidget {
  final SharedPreferences prefs;
  const ScanPage(this.prefs, {super.key});
  @override
  State<ScanPage> createState() => _ScanPageState();
}

class _ScanPageState extends State<ScanPage> {
  final MobileScannerController ctrl =
      MobileScannerController(formats: [BarcodeFormat.qrCode]);
  bool busy = false;

  @override
  void dispose() {
    ctrl.dispose();
    Voice.stop();
    super.dispose();
  }

  Future<void> alertMsg(String msg) async {
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.warning_amber, color: Colors.orange, size: 40),
        content: Text(msg, style: const TextStyle(fontSize: 17)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('ठीक छ (OK)'))
        ],
      ),
    );
  }

  Future<void> onDetect(BarcodeCapture cap) async {
    if (busy || cap.barcodes.isEmpty) return;
    final raw = cap.barcodes.first.rawValue;
    if (raw == null) return;
    busy = true;
    await ctrl.stop();
    try {
      final q = parseQr(raw);
      if (q.acNo != widget.prefs.getString('ac')) {
        throw 'यो QR अर्को खाताको हो (This QR belongs to another account).';
      }
      final existing = await Db.find(q.txnId);
      if (q.type == 'ADD') {
        if (existing != null) {
          throw 'यो कारोबार पहिले नै दर्ता भइसकेको छ (Duplicate transaction ${q.txnId}).';
        }
      } else {
        if (existing == null) {
          throw 'कारोबार भेटिएन (Transaction ${q.txnId} not found).';
        }
        if (existing['status'] == 'CANCELLED') {
          throw 'यो कारोबार पहिले नै रद्द भइसकेको छ (Already cancelled).';
        }
      }
      final accepted = await confirmSheet(q);
      if (accepted == true) {
        if (q.type == 'ADD') {
          await Db.addDeposit(q);
        } else {
          await Db.cancel(q.txnId);
        }
        await widget.prefs.setDouble('balance', q.balance);
        await Voice.speak(q.type == 'ADD'
            ? 'तपाईंको खातामा ${fmt(q.amount)} रुपैयाँ जम्मा भयो।'
            : '${fmt(q.amount)} रुपैयाँ रद्द गरियो।');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(q.type == 'ADD'
                  ? 'जम्मा भयो (Deposit saved)'
                  : 'रद्द भयो (Entry cancelled)')));
          Navigator.pop(context);
        }
        return;
      }
    } on String catch (m) {
      Voice.speak('कृपया ध्यान दिनुहोस्।');
      if (mounted) await alertMsg(m);
    } catch (e) {
      if (mounted) await alertMsg('त्रुटि (Error): $e');
    }
    busy = false;
    if (mounted) await ctrl.start();
  }

  Future<bool?> confirmSheet(QrData q) {
    final add = q.type == 'ADD';
    final color = add ? Colors.green.shade800 : Colors.red.shade800;
    final amt = fmt(q.amount);
    Voice.speak(add
        ? 'तपाईंको खातामा $amt रुपैयाँ जम्मा हुँदैछ। कृपया स्वीकार गर्नुहोस्।'
        : 'गल्तीले जम्मा भएको $amt रुपैयाँ रद्द गरिँदैछ। कृपया स्वीकार गर्नुहोस्।');
    return showModalBottomSheet<bool>(
      context: context,
      isDismissible: false,
      enableDrag: false,
      isScrollControlled: true,
      backgroundColor: add ? Colors.green.shade50 : Colors.orange.shade50,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(add ? Icons.savings : Icons.warning_amber_rounded,
                size: 56, color: color),
            const SizedBox(height: 8),
            Text(
                add
                    ? 'नयाँ बचत जम्मा (New Deposit): रु. $amt'
                    : 'गल्ती रकम रद्द (Cancel Wrong Entry): -रु. $amt',
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: 24, fontWeight: FontWeight.w900, color: color)),
            const SizedBox(height: 8),
            Text('कारोबार: ${q.txnId}   •   मिति: ${q.date}',
                style: const TextStyle(fontSize: 15)),
            Text('नयाँ मौज्दात (New Balance): रु. ${fmt(q.balance)}',
                style: const TextStyle(fontSize: 16)),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              height: 64,
              child: FilledButton(
                style: FilledButton.styleFrom(backgroundColor: color),
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(
                    add
                        ? 'स्वीकार गर्नुहोस् (ACCEPT DEPOSIT)'
                        : 'रद्द स्वीकार गर्नुहोस् (ACCEPT DELETE)',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        fontSize: 19, fontWeight: FontWeight.bold)),
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              height: 52,
              child: OutlinedButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('रद्द (Cancel)',
                    style: TextStyle(fontSize: 18)),
              ),
            ),
          ]),
        ),
      ),
    ).whenComplete(() => Voice.stop());
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
          title: Text('QR स्क्यान — A/C ${widget.prefs.getString('ac')}')),
      body: Stack(children: [
        MobileScanner(controller: ctrl, onDetect: onDetect),
        Align(
          alignment: Alignment.bottomCenter,
          child: Container(
            width: double.infinity,
            color: Colors.black54,
            padding: const EdgeInsets.all(14),
            child: const Text(
                'सहकारीको QR क्यामेरा अगाडि राख्नुहोस्\n(Point camera at the collector QR)',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white, fontSize: 16)),
          ),
        ),
      ]),
    );
  }
}
