import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart'; // Windows桌面端sqflite支持
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/* ============================================================
 * 指南十 local_store —— 主题记忆 + 备忘录 + 搜索导出
 * 存储选型（三问答案）：
 *   主题开关 = 少量配置 → shared_preferences（整体一份、不按条件查、不敏感）
 *   备忘录   = 多条结构化记录、要条件查/置顶 → sqflite
 *   JSON导出 = 整体一份快照 → 文件（path_provider 文档目录）
 * 独立研究任务（选1）：数据库版本迁移实验——version=2 加 color 列，
 *   onCreate 同步新 DDL + onUpgrade 补 ALTER，老数据一条不丢。
 * ============================================================ */

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Windows桌面端：初始化sqflite的FFI实现（否则openDatabase会失败）
  if (Platform.isWindows || Platform.isLinux) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  // 步骤一：读在 initState 异步完成（首次 null 给默认值 false=浅色）
  final prefs = await SharedPreferences.getInstance();
  final dark = prefs.getBool('darkMode') ?? false;
  runApp(MyApp(initialDark: dark));
}

class MyApp extends StatefulWidget {
  final bool initialDark;
  const MyApp({super.key, required this.initialDark});

  // 供子页面切换主题后回调到这里重建 MaterialApp
  static dynamic of(BuildContext context) =>
      context.findAncestorStateOfType<_MyAppState>();

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  late bool _dark = widget.initialDark;

  Future<void> toggleTheme(bool v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('darkMode', v); // 写后立即生效，落盘由插件完成
    setState(() => _dark = v);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'local_store',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
          colorSchemeSeed: Colors.teal, brightness: Brightness.light),
      darkTheme: ThemeData(
          colorSchemeSeed: Colors.teal, brightness: Brightness.dark),
      themeMode: _dark ? ThemeMode.dark : ThemeMode.light,
      home: const NotesHomePage(),
    );
  }
}

/* ================= 备忘录数据层（sqflite） ================= */
class Note {
  final int? id;
  final String title;
  final String body;
  final int pinned; // 1=置顶
  final String updatedAt;
  final int? color; // 步骤三/迁移：version=2 新增列
  const Note(
      {this.id,
      required this.title,
      required this.body,
      required this.pinned,
      required this.updatedAt,
      this.color});

  Map<String, dynamic> toMap() => {
        if (id != null) 'id': id,
        'title': title,
        'body': body,
        'pinned': pinned,
        'updatedAt': updatedAt,
        'color': color ?? 0,
      };

  factory Note.fromMap(Map<String, dynamic> m) => Note(
        id: m['id'] as int?,
        title: m['title'] as String,
        body: m['body'] as String? ?? '',
        pinned: m['pinned'] as int? ?? 0,
        updatedAt: m['updatedAt'] as String? ?? '',
        color: m['color'] as int? ?? 0,
      );
}

class NotesDB {
  static Database? _db;

  static Future<Database> instance() async {
    if (_db != null) return _db!;
    // Windows FFI 下 getDatabasesPath() 不可用，改用应用文档目录
    final dir = await getApplicationDocumentsDirectory();
    _db = await openDatabase(
      p.join(dir.path, 'notes.db'),
      version: 2, // 独立研究：升到 2，新增 color 列
      onCreate: (db, v) async {
        // 新库直接建最新表（含 color 列）
        await db.execute('''
          CREATE TABLE notes(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL,
            body TEXT,
            pinned INT DEFAULT 0,
            updatedAt TEXT,
            color INT DEFAULT 0
          )''');
      },
      onUpgrade: (db, oldV, newV) async {
        // 老用户从 v1 升级：补 color 列，老数据保留
        if (oldV < 2) {
          await db.execute('ALTER TABLE notes ADD COLUMN color INT DEFAULT 0');
        }
      },
    );
    return _db!;
  }

  static Future<List<Note>> queryAll() async {
    final db = await instance();
    // 置顶优先，再按更新时间倒序
    final rows =
        await db.query('notes', orderBy: 'pinned DESC, updatedAt DESC');
    return rows.map(Note.fromMap).toList();
  }

  static Future<List<Note>> search(String kw) async {
    final db = await instance();
    // 参数化防注入：whereArgs 传值，输入成不了 SQL 代码
    final rows = await db.query(
      'notes',
      where: 'title LIKE ?',
      whereArgs: ['%$kw%'],
      orderBy: 'pinned DESC, updatedAt DESC',
    );
    return rows.map(Note.fromMap).toList();
  }

  static Future<int> insert(Note n) async {
    final db = await instance();
    return db.insert('notes', n.toMap());
  }

  static Future<int> update(Note n) async {
    final db = await instance();
    return db.update('notes', n.toMap(),
        where: 'id = ?', whereArgs: [n.id]);
  }

  static Future<int> delete(int id) async {
    final db = await instance();
    return db.delete('notes', where: 'id = ?', whereArgs: [id]);
  }

  /// 导出全部 notes 到文档目录 JSON 文件
  static Future<String> exportJson() async {
    final notes = await queryAll();
    final dir = await getApplicationDocumentsDirectory();
    final file = File('${dir.path}/notes_export.json');
    await file.writeAsString(
        jsonEncode(notes.map((n) => n.toMap()).toList()));
    return file.path;
  }
}

/* ================= 主页：备忘录列表 + 搜索 + 导出 ================= */
class NotesHomePage extends StatefulWidget {
  const NotesHomePage({super.key});

  @override
  State<NotesHomePage> createState() => _NotesHomePageState();
}

class _NotesHomePageState extends State<NotesHomePage> {
  List<Note> _notes = [];
  final _searchCtrl = TextEditingController();
  String _kw = '';

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final list =
        _kw.isEmpty ? await NotesDB.queryAll() : await NotesDB.search(_kw);
    setState(() => _notes = list);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('备忘录'),
        actions: [
          // 步骤一：主题切换开关——写入 shared_preferences，重启保持
          IconButton(
            icon: const Icon(Icons.brightness_6),
            tooltip: '切换深浅色主题',
            onPressed: () async {
              final prefs = await SharedPreferences.getInstance();
              final now = prefs.getBool('darkMode') ?? false;
              if (context.mounted) MyApp.of(context)?.toggleTheme(!now);
            },
          ),
          IconButton(
            icon: const Icon(Icons.download),
            tooltip: '导出JSON',
            onPressed: () async {
              final path = await NotesDB.exportJson();
              if (context.mounted) {
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text('已导出到 $path')));
              }
            },
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(8),
            child: TextField(
              controller: _searchCtrl,
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search),
                hintText: '按关键词搜索标题',
                suffixIcon: IconButton(
                  icon: const Icon(Icons.clear),
                  onPressed: () {
                    _searchCtrl.clear();
                    setState(() => _kw = '');
                    _reload();
                  },
                ),
              ),
              onSubmitted: (v) {
                setState(() => _kw = v.trim());
                _reload();
              },
            ),
          ),
          Expanded(
            child: _notes.isEmpty
                // 自主实践：空结果友好提示
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.inbox, size: 64, color: Colors.grey[400]),
                        const SizedBox(height: 12),
                        Text(_kw.isEmpty ? '暂无备忘录，点右下新增' : '未找到「$_kw」相关备忘录'),
                      ],
                    ),
                  )
                : ListView.builder(
                    itemCount: _notes.length,
                    itemBuilder: (context, i) {
                      final n = _notes[i];
                      return ListTile(
                        leading: Icon(
                          n.pinned == 1
                              ? Icons.push_pin
                              : Icons.note,
                          color: n.pinned == 1 ? Colors.orange : null,
                        ),
                        title: Text(n.title),
                        subtitle: Text('${n.body}  ·  ${n.updatedAt}'),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete),
                          onPressed: () async {
                            await NotesDB.delete(n.id!);
                            _reload();
                          },
                        ),
                        onTap: () => _openEditor(n),
                      );
                    },
                  ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () => _openEditor(null),
        child: const Icon(Icons.add),
      ),
    );
  }

  /// 新增/编辑：表单复用第8课校验（标题必填）
  Future<void> _openEditor(Note? existing) async {
    final titleCtrl =
        TextEditingController(text: existing?.title ?? '');
    final bodyCtrl = TextEditingController(text: existing?.body ?? '');
    final formKey = GlobalKey<FormState>();
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(existing == null ? '新增备忘录' : '编辑备忘录'),
        content: Form(
          key: formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                controller: titleCtrl,
                decoration: const InputDecoration(labelText: '标题'),
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? '标题不能为空' : null,
              ),
              TextFormField(
                controller: bodyCtrl,
                decoration: const InputDecoration(labelText: '内容'),
              ),
            ],
          ),
        ),
        actions: [
          if (existing != null)
            TextButton(
              onPressed: () async {
                // 置顶切换
                await NotesDB.update(Note(
                  id: existing.id,
                  title: existing.title,
                  body: existing.body,
                  pinned: existing.pinned == 1 ? 0 : 1,
                  updatedAt: DateTime.now().toString().substring(0, 19),
                  color: existing.color,
                ));
                if (ctx.mounted) Navigator.pop(ctx);
                _reload();
              },
              child: Text(existing.pinned == 1 ? '取消置顶' : '置顶'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: () async {
              if (formKey.currentState!.validate()) {
                final now = DateTime.now().toString().substring(0, 19);
                if (existing == null) {
                  await NotesDB.insert(Note(
                    title: titleCtrl.text.trim(),
                    body: bodyCtrl.text.trim(),
                    pinned: 0,
                    updatedAt: now,
                  ));
                } else {
                  await NotesDB.update(Note(
                    id: existing.id,
                    title: titleCtrl.text.trim(),
                    body: bodyCtrl.text.trim(),
                    pinned: existing.pinned,
                    updatedAt: now,
                    color: existing.color,
                  ));
                }
                if (ctx.mounted) Navigator.pop(ctx);
                _reload();
              }
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }
}
