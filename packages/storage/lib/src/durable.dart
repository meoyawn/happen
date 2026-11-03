// Port of pi/packages/durable/src/storage/sqlite/storage.ts at 35dfa757.
// The public operations below are used by the Happen adapter and conformance
// tests. JSON records, delta tuples, logical sequences and refusal semantics
// follow Durable; SQLite transactions remain owned by the session writer.
import 'dart:convert';

import 'package:protocol/protocol.dart';
import 'package:telemetry/telemetry.dart';

class DurableSqlite {
  DurableSqlite(this.db) {
    db.execute(r'''
      CREATE TABLE IF NOT EXISTS durable_metadata (
        singleton INTEGER PRIMARY KEY CHECK(singleton IS 1),
        next_id TEXT NOT NULL, next_seq INTEGER NOT NULL
      ) STRICT;
      INSERT OR IGNORE INTO durable_metadata VALUES (1, '2', 1);
      CREATE TABLE IF NOT EXISTS record_ids (
        id INTEGER PRIMARY KEY,
        record_type TEXT NOT NULL CHECK(record_type IN ('conversation','entry','task','submission','document'))
      ) STRICT;
      CREATE TABLE IF NOT EXISTS conversations (
        id INTEGER PRIMARY KEY, owner_conversation_id INTEGER,
        owner_task_id INTEGER, record TEXT NOT NULL CHECK(json_valid(record))
      ) STRICT;
      CREATE INDEX IF NOT EXISTS conversations_by_owner_conversation ON conversations(owner_conversation_id,id);
      CREATE INDEX IF NOT EXISTS conversations_by_owner_task ON conversations(owner_task_id,id);
      CREATE TABLE IF NOT EXISTS entries (
        id INTEGER PRIMARY KEY, conversation_id INTEGER NOT NULL, head INTEGER,
        commit_seq INTEGER NOT NULL, record TEXT NOT NULL CHECK(json_valid(record))
      ) STRICT;
      CREATE INDEX IF NOT EXISTS entries_by_conversation ON entries(conversation_id,id DESC);
      CREATE INDEX IF NOT EXISTS entry_heads_by_conversation ON entries(conversation_id,id DESC) WHERE head IS NOT NULL;
      CREATE TABLE IF NOT EXISTS tasks (
        id INTEGER PRIMARY KEY, conversation_id INTEGER NOT NULL, kind TEXT NOT NULL,
        status TEXT NOT NULL CHECK(status IN ('pending','running','waiting','sleeping','completing','terminal')),
        abort_requested INTEGER NOT NULL CHECK(abort_requested IN (0,1)),
        background INTEGER NOT NULL CHECK(background IN (0,1)),
        record TEXT NOT NULL CHECK(json_valid(record))
      ) STRICT;
      CREATE INDEX IF NOT EXISTS tasks_by_status ON tasks(status,id);
      CREATE INDEX IF NOT EXISTS tasks_by_conversation ON tasks(conversation_id,id);
      CREATE INDEX IF NOT EXISTS tasks_by_kind ON tasks(kind,id);
      CREATE INDEX IF NOT EXISTS tasks_by_abort_requested ON tasks(abort_requested,id);
      CREATE INDEX IF NOT EXISTS tasks_by_background ON tasks(background,id);
      CREATE TABLE IF NOT EXISTS submissions (
        id INTEGER PRIMARY KEY, conversation_id INTEGER NOT NULL, request_id TEXT,
        status TEXT NOT NULL CHECK(status IN ('queued','placed','done','unanswered')),
        record TEXT NOT NULL CHECK(json_valid(record))
      ) STRICT;
      CREATE INDEX IF NOT EXISTS submissions_by_request ON submissions(conversation_id,request_id);
      CREATE INDEX IF NOT EXISTS submissions_by_conversation ON submissions(conversation_id,id);
      CREATE INDEX IF NOT EXISTS submissions_by_status ON submissions(status,id);
      CREATE TABLE IF NOT EXISTS documents (
        id INTEGER PRIMARY KEY, kind TEXT NOT NULL,
        family INTEGER NOT NULL CHECK(family IN (0,1)), key_value TEXT NOT NULL,
        scope_kind TEXT NOT NULL CHECK(scope_kind IN ('session','conversation','task')),
        owner_id INTEGER NOT NULL, created_at INTEGER NOT NULL, retired_at INTEGER,
        record TEXT NOT NULL CHECK(json_valid(record))
      ) STRICT;
      CREATE INDEX IF NOT EXISTS documents_by_address
        ON documents(kind,scope_kind,owner_id,family,key_value,created_at DESC,retired_at);
      CREATE INDEX IF NOT EXISTS documents_by_scope ON documents(scope_kind,owner_id,id);
      CREATE INDEX IF NOT EXISTS documents_by_scope_kind ON documents(scope_kind,owner_id,kind,id);
      CREATE TABLE IF NOT EXISTS document_revisions (
        document_id INTEGER NOT NULL, seq INTEGER NOT NULL,
        kind TEXT NOT NULL CHECK(kind IN ('base','delta')), version INTEGER NOT NULL,
        content TEXT NOT NULL CHECK(json_valid(content)), PRIMARY KEY(document_id,seq)
      ) STRICT;
      CREATE INDEX IF NOT EXISTS document_revisions_by_kind ON document_revisions(document_id,kind,seq DESC);
    ''');
    nextId = int.parse(db.select('SELECT next_id FROM durable_metadata').single['next_id'] as String);
  }

  final TracedDatabase db;
  late int nextId;
  bool closed = false;
  void checkOpen() { if (closed) throw StateError('SqliteStorage is closed'); }
  int mintId() {
    checkOpen();
    if (nextId > 9007199254740991) throw StateError('ID space is exhausted');
    return nextId++;
  }
  void close() { checkOpen(); closed = true; db.close(); }
  Json? record(String table, int id) {
    checkOpen();
    if (!{'conversations','entries','tasks','submissions','documents'}.contains(table)) {
      throw ArgumentError('Unknown record table');
    }
    final row = db.select('SELECT record FROM $table WHERE id IS ?', [id]).firstOrNull;
    return row == null ? null : jsonObject(jsonDecode(row['record'] as String));
  }

  Json commit(List<List<Json>> batches, {void Function(int index, int seq)? receive}) {
    checkOpen();
    db.execute('BEGIN');
    late Json result;
    try { result = applyBatches(batches); db.execute('COMMIT'); }
    catch (_) { db.execute('ROLLBACK'); rethrow; }
    for (final (i, seq) in (result['seqs'] as List<int>).indexed) { receive?.call(i, seq); }
    return result;
  }

  // Used inside the Happen writer's transaction so bridge metadata and the
  // reference records cannot become visible at different durability boundaries.
  Json applyBatches(List<List<Json>> batches) {
    checkOpen();
    final metadata = db.select('SELECT next_id,next_seq FROM durable_metadata').single;
    var next = metadata['next_seq'] as int;
    final seqs = <int>[];
    String? refused;
    for (final batch in batches) {
      late Map<int, Json> actions;
      try { actions = _checkBatch(batch); }
      on DurableRefusal catch (error) { refused = error.message; break; }
      final seq = next++;
      for (final write in batch) { _tableWrite(write, seq); }
      for (final action in actions.values) { _documentWrite(action, seq); }
      seqs.add(seq);
      for (final write in batch) {
        final id = (write['value']?['id'] ?? write['record']?['id'] ?? write['id']) as int;
        if (id >= nextId) nextId = id + 1;
      }
    }
    if (seqs.isNotEmpty) {
      final storedNext = int.parse(metadata['next_id'] as String);
      db.execute('UPDATE durable_metadata SET next_id = ?,next_seq = ? WHERE singleton IS 1',
        ['${nextId > storedNext ? nextId : storedNext}', next]);
    }
    return {'stored': seqs.length, 'seqs': seqs, if (refused != null) 'refused': refused};
  }

  Never refuse(String message) => throw DurableRefusal(message);
  Map<int, Json> _checkBatch(List<Json> writes) {
    final actions = <int, Json>{};
    final identities = <int, String>{};
    for (final write in writes) {
      final type = requiredString(write, 'type');
      final tableType = type.startsWith('document.') ? 'document' : type;
      if (!{'conversation','entry','task','submission','document'}.contains(tableType)) {
        refuse('Unknown write $type');
      }
      final id = (write['value']?['id'] ?? write['record']?['id'] ?? write['id']) as int;
      if (id < 1 || id > 9007199254740991) refuse('Invalid record ID $id');
      final creating = type == 'conversation' || type == 'entry' ||
          type == 'document.create' || type == 'document.copy';
      final prior = identities[id] ??
          db.select('SELECT record_type FROM record_ids WHERE id IS ?', [id]).firstOrNull?['record_type'] as String?;
      if (prior != null && (prior != tableType || creating)) refuse('ID $id already belongs to $prior');
      identities[id] = tableType;
      if (tableType != 'document') continue;
      final action = actions.putIfAbsent(id, () => {'id': id});
      switch (type) {
        case 'document.create':
        case 'document.copy':
          if (action.containsKey('create') || action.containsKey('content')) {
            refuse('Document $id cannot be created and changed in one commit');
          }
          action['create'] = write['record'];
          if (type == 'document.copy') { action['copy'] = write['source']; }
          else { action['content'] = write['content']; }
        case 'document.change':
          if (action.containsKey('create') || action.containsKey('content')) {
            refuse('Document $id has more than one content action');
          }
          action['content'] = write['content'];
        case 'document.retire':
          if (action['retire'] == true) refuse('Document $id is retired more than once');
          action['retire'] = true;
      }
    }
    final addresses = <String, int>{};
    for (final action in actions.values) {
      final id = action['id'] as int;
      final create = action['create'] as Json?;
      final stored = record('documents', id);
      if (create == null && (stored == null || stored['retiredAt'] != null)) {
        refuse('Document $id is missing or retired');
      }
      final doc = create ?? stored!;
      if (create != null && action['retire'] != true) {
        final key = _addressKey(doc);
        final other = addresses[key];
        if (other != null) refuse('Document address already has a current incarnation');
        addresses[key] = id;
        final current = findDocument(doc);
        if (current != null && actions[current['id']]?['retire'] != true) {
          refuse('Document address already has a current incarnation');
        }
      }
      if (action['copy'] case final Json source) {
        if (actions.containsKey(source['id'])) refuse('Document copy source changes in this commit');
        final from = document(source['id'] as int, at: source['at'] ?? 'current');
        if (from == null) refuse('Fork source document cannot be read');
        final fromRecord = from['record'] as Json;
        if (fromRecord['scope']['kind'] != 'conversation' || doc['scope']['kind'] != 'conversation' ||
            fromRecord['kind'] != doc['kind'] || fromRecord['key'] != doc['key'] ||
            fromRecord['history'] != doc['history'] || fromRecord['fork'] != doc['fork']) {
          refuse('Fork source document does not match the copied record');
        }
        action['content'] = {'kind':'base','version':from['version'],'value':from['value']};
      }
      final content = action['content'] as Json?;
      if (create != null && content?['kind'] != 'base') refuse('Document creation needs a base');
      if (content?['kind'] == 'delta') {
        final current = document(id);
        if (current == null || current['version'] != content!['version']) {
          refuse('Document delta version does not match its base');
        }
        // Invalid deltas refuse before any writes, including mixed table writes.
        try { applyDurableDelta(current['value'], content['ops'] as List); }
        catch (_) { refuse('Invalid document delta'); }
      }
    }
    return actions;
  }

  void _claim(int id, String type) =>
      db.execute('INSERT OR IGNORE INTO record_ids(id,record_type) VALUES (?,?)', [id,type]);
  void _tableWrite(Json write, int seq) {
    final type = write['type'];
    if ((type as String).startsWith('document.')) return;
    final value = jsonObject(write['value']), id = value['id'] as int;
    _claim(id,type);
    switch (type) {
      case 'conversation':
        db.execute('INSERT INTO conversations VALUES (?,?,?,?)',
          [id,value['owner']?['conversationId'],value['owner']?['taskId'],jsonEncode(value)]);
      case 'entry':
        db.execute('INSERT INTO entries VALUES (?,?,?,?,?)',
          [id,value['conversationId'],value['head'],seq,jsonEncode(value)]);
      case 'task':
        db.execute('''INSERT INTO tasks VALUES (?,?,?,?,?,?,?)
          ON CONFLICT(id) DO UPDATE SET conversation_id=excluded.conversation_id,
          kind=excluded.kind,status=excluded.status,abort_requested=excluded.abort_requested,
          background=excluded.background,record=excluded.record''',
          [id,value['conversationId'],indexed(value['kind']),value['state']['status'],
            value['abortRequested'] == true ? 1 : 0,value['background'] == true ? 1 : 0,jsonEncode(value)]);
      case 'submission':
        db.execute('''INSERT INTO submissions VALUES (?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
          conversation_id=excluded.conversation_id,request_id=excluded.request_id,
          status=excluded.status,record=excluded.record''',
          [id,value['conversationId'],value['requestId'] == null ? null : indexed(value['requestId']),
            value['status'],jsonEncode(value)]);
    }
  }

  void _documentWrite(Json action, int seq) {
    final id = action['id'] as int;
    Json doc;
    if (action['create'] case final Json create) {
      doc = {...create,'createdAt':seq,if(action['retire'] == true)'retiredAt':seq};
      final scope = jsonObject(doc['scope']);
      _claim(id,'document');
      db.execute('INSERT INTO documents VALUES (?,?,?,?,?,?,?,?,?)',
        [id,indexed(doc['kind']),doc.containsKey('key') ? 1 : 0,indexed(doc['key'] ?? ''),
          scope['kind'],scope['conversationId'] ?? scope['taskId'] ?? 0,seq,doc['retiredAt'],jsonEncode(doc)]);
    } else {
      doc = record('documents',id)!;
    }
    if (action['content'] case final Json content) {
      if (content['kind'] == 'base' && currentOnly(doc)) {
        db.execute('DELETE FROM document_revisions WHERE document_id IS ?', [id]);
      }
      db.execute('INSERT INTO document_revisions VALUES (?,?,?,?,?)',
        [id,seq,content['kind'],content['version'],
          jsonEncode(content['kind'] == 'base' ? content['value'] : content['ops'])]);
    }
    if (action['retire'] == true) {
      if (action['create'] == null) {
        doc['retiredAt'] = seq;
        db.execute('UPDATE documents SET retired_at = ?,record = ? WHERE id IS ?', [seq,jsonEncode(doc),id]);
      }
      if (currentOnly(doc)) {
        db.execute('DELETE FROM document_revisions WHERE document_id IS ?', [id]);
      }
    }
  }

  Json? document(int id, {Object at = 'current'}) {
    checkOpen();
    final doc = record('documents',id);
    if (doc == null) return null;
    final cutoff = at == 'current' ? 9223372036854775807 : at as int;
    if (at != 'current' && currentOnly(doc)) {
      refuse('Document $id does not retain historical content');
    }
    if ((doc['createdAt'] as int) > cutoff ||
        (doc['retiredAt'] != null && (doc['retiredAt'] as int) <= cutoff) ||
        (at == 'current' && doc['retiredAt'] != null)) return null;
    final base = db.select("""SELECT * FROM document_revisions WHERE document_id IS ?
      AND kind IS 'base' AND seq <= ? ORDER BY seq DESC LIMIT 1""", [id,cutoff]).firstOrNull;
    if (base == null) return null;
    dynamic value = jsonDecode(base['content'] as String);
    var deltas = 0;
    for (final row in db.select('''SELECT * FROM document_revisions
      WHERE document_id IS ? AND seq > ? AND seq <= ? ORDER BY seq''',[id,base['seq'],cutoff])) {
      if (row['kind'] != 'delta' || row['version'] != base['version']) throw StateError('Invalid revision chain');
      value = applyDurableDelta(value,jsonDecode(row['content'] as String) as List);
      deltas++;
    }
    return {'record':doc,'version':base['version'],'value':value,'deltasSinceBase':deltas};
  }
  Json? findDocument(Json address, {Object at = 'current'}) {
    checkOpen();
    final scope = jsonObject(address['scope']);
    final cutoff = at == 'current' ? 9223372036854775807 : at as int;
    final row = db.select('''SELECT record FROM documents
      WHERE kind IS ? AND scope_kind IS ? AND owner_id IS ? AND family IS ? AND key_value IS ?
      AND created_at <= ? AND (retired_at IS NULL OR retired_at > ?)
      ORDER BY created_at DESC LIMIT 1''',
      [indexed(address['kind']),scope['kind'],scope['conversationId'] ?? scope['taskId'] ?? 0,
        address.containsKey('key') ? 1 : 0,indexed(address['key'] ?? ''),cutoff,cutoff]).firstOrNull;
    return row == null ? null : jsonObject(jsonDecode(row['record'] as String));
  }
  Json scan(String table, {Json query = const {}, int limit = 100, String? cursor}) {
    checkOpen();
    if (!{'conversations','entries','tasks','submissions','documents'}.contains(table)) throw ArgumentError(table);
    final decoded = cursor == null ? null : jsonObject(jsonDecode(utf8.decode(base64Url.decode(cursor))));
    final order = decoded?['order'] ?? query['order'] ?? (table == 'entries' ? 'descending' : 'ascending');
    final ascending = order == 'ascending';
    final clauses = <String>[], params = <Object?>[];
    clauses.add('id ${ascending ? '>' : '<'} ?');
    params.add(decoded?['id'] ?? (ascending ? 0 : 9223372036854775807));
    for (final (key,column) in [
      ('conversationId','conversation_id'),('ownerConversationId','owner_conversation_id'),
      ('ownerTaskId','owner_task_id'),('kind','kind'),('status','status'),
      ('abortRequested','abort_requested'),('background','background'),('requestId','request_id'),
    ]) {
      if (!query.containsKey(key)) continue;
      clauses.add('$column IS ?');
      final value = query[key];
      params.add(value is bool ? (value ? 1 : 0) : (key == 'kind' || key == 'requestId' ? indexed(value) : value));
    }
    if (table == 'documents') {
      final scope = jsonObject(query['scope']);
      clauses.add('scope_kind IS ? AND owner_id IS ?');
      params.addAll([scope['kind'],scope['conversationId'] ?? scope['taskId'] ?? 0]);
      final at = query['at'] == null || query['at'] == 'current' ? 9223372036854775807 : query['at'];
      clauses.add('created_at <= ? AND (retired_at IS NULL OR retired_at > ?)');
      params.addAll([at,at]);
    }
    final rows = db.select('SELECT id,record FROM $table WHERE ${clauses.join(' AND ')} ORDER BY id ${ascending ? 'ASC' : 'DESC'} LIMIT ?',
      [...params,limit+1]);
    final selected = rows.take(limit).toList();
    return {'items':[for(final row in selected)jsonDecode(row['record'] as String)],
      if(rows.length > limit)'cursor':base64Url.encode(utf8.encode(jsonEncode({'id':selected.last['id'],'order':order})))};
  }
  List<Json> history(int conversationId) {
    checkOpen();
    final chain = <Json>[];
    Json? current = record('conversations',conversationId);
    int? cap;
    while (current != null) {
      final rows = db.select('SELECT record FROM entries WHERE conversation_id IS ? AND (? IS NULL OR id <= ?) ORDER BY id DESC',
        [current['id'],cap,cap]);
      chain.addAll(rows.map((row)=>jsonObject(jsonDecode(row['record'] as String))));
      final parent = current['parent'] as Json?;
      if (parent == null) break;
      cap = parent['at'] as int;
      current = record('conversations',parent['conversationId'] as int);
    }
    return chain;
  }
}

class DurableRefusal implements Exception {
  const DurableRefusal(this.message);
  final String message;
  @override String toString() => message;
}
String indexed(Object? value) => jsonEncode(value);
bool currentOnly(Json doc) => doc['scope']['kind'] != 'conversation' || doc['history'] == 'latest';
String _addressKey(Json doc) => jsonEncode([doc['kind'],doc['scope'],doc.containsKey('key'),doc['key']]);

dynamic applyDurableDelta(dynamic original, List ops) {
  dynamic root = jsonDecode(jsonEncode(original));
  for (final raw in ops) {
    final op = raw as List, kind = op[0];
    if (kind == 'r') { root = jsonDecode(jsonEncode(op[1])); continue; }
    final path = op[1] as List;
    dynamic target = root;
    for (final key in path.take(path.length - (kind == 's' || kind == 'd' ? 1 : 0))) { target = target[key]; }
    switch (kind) {
      case 's': target[path.last] = jsonDecode(jsonEncode(op[2]));
      case 'd': (target as Map).remove(path.last);
      case 'a':
      case 't':
        dynamic parent = root;
        for (final key in path.take(path.length-1)) { parent=parent[key]; }
        final text = parent[path.last] as String;
        parent[path.last] = kind == 'a' ? text+(op[2] as String) : text.substring(0,op[2] as int);
      case 'p': (target as List).replaceRange(op[2] as int,(op[2] as int)+(op[3] as int),jsonDecode(jsonEncode(op[4])) as List);
      case 'm':
        final before = List<dynamic>.of(target as List);
        for (final (i,from) in (op[2] as List).indexed) { target[i] = before[from as int]; }
      default: throw FormatException('Unknown delta $kind');
    }
  }
  return root;
}
