// Storage port of OpenCode core bus.ts and session/projector.ts, 3ba597f7.
import 'dart:convert';

import 'package:protocol/protocol.dart';
import 'package:telemetry/telemetry.dart';

class OpenCodeSqlite {
  OpenCodeSqlite(this.db) {
    db.execute(r'''
      CREATE TABLE IF NOT EXISTS event_sequence (
        aggregate_id TEXT PRIMARY KEY, seq INTEGER NOT NULL, owner_id TEXT
      );
      CREATE TABLE IF NOT EXISTS event (
        id TEXT PRIMARY KEY, aggregate_id TEXT NOT NULL REFERENCES event_sequence(aggregate_id),
        seq INTEGER NOT NULL, created INTEGER NOT NULL DEFAULT 0, type TEXT NOT NULL, data TEXT NOT NULL
      );
      CREATE UNIQUE INDEX IF NOT EXISTS event_aggregate_seq ON event(aggregate_id,seq);
      CREATE INDEX IF NOT EXISTS event_aggregate_type_seq ON event(aggregate_id,type,seq);
      CREATE TABLE IF NOT EXISTS session_v2 (
        id TEXT PRIMARY KEY,project_id TEXT NOT NULL,workspace_id TEXT,parent_id TEXT,
        fork_session_id TEXT,fork_boundary TEXT,slug TEXT NOT NULL,directory TEXT NOT NULL,
        path TEXT,title TEXT NOT NULL,version TEXT NOT NULL,share_url TEXT,
        summary_additions INTEGER,summary_deletions INTEGER,summary_files INTEGER,summary_diffs TEXT,
        metadata TEXT,cost INTEGER NOT NULL DEFAULT 0,tokens_input INTEGER NOT NULL DEFAULT 0,
        tokens_output INTEGER NOT NULL DEFAULT 0,tokens_reasoning INTEGER NOT NULL DEFAULT 0,
        tokens_cache_read INTEGER NOT NULL DEFAULT 0,tokens_cache_write INTEGER NOT NULL DEFAULT 0,
        revert TEXT,permission TEXT,agent TEXT,model TEXT,
        time_created INTEGER NOT NULL,time_updated INTEGER NOT NULL,time_busy INTEGER,time_idle INTEGER,
        time_viewed INTEGER,idle_outcome TEXT,time_compacting INTEGER,time_archived INTEGER,
        time_suspended INTEGER,resume_attempts INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS session_message (
        id TEXT PRIMARY KEY,session_id TEXT NOT NULL REFERENCES session_v2(id) ON DELETE CASCADE,
        type TEXT NOT NULL,seq INTEGER NOT NULL,time_created INTEGER NOT NULL,
        time_updated INTEGER NOT NULL,data TEXT NOT NULL
      );
      CREATE UNIQUE INDEX IF NOT EXISTS session_message_session_seq ON session_message(session_id,seq);
      CREATE INDEX IF NOT EXISTS session_message_session_type_seq ON session_message(session_id,type,seq);
      CREATE INDEX IF NOT EXISTS session_message_session_time_created ON session_message(session_id,time_created,id);
      CREATE INDEX IF NOT EXISTS session_message_time_created ON session_message(time_created);
      CREATE TABLE IF NOT EXISTS session_part (
        message_id TEXT NOT NULL REFERENCES session_message(id) ON DELETE CASCADE,
        session_id TEXT NOT NULL REFERENCES session_v2(id) ON DELETE CASCADE,
        ordinal INTEGER NOT NULL,type TEXT NOT NULL,call_id TEXT,
        time_created INTEGER NOT NULL,time_updated INTEGER NOT NULL,data TEXT NOT NULL,
        PRIMARY KEY(message_id,ordinal)
      );
      CREATE INDEX IF NOT EXISTS session_part_session ON session_part(session_id,message_id,ordinal);
      CREATE TABLE IF NOT EXISTS session_inbox (
        id TEXT PRIMARY KEY,session_id TEXT NOT NULL REFERENCES session_v2(id) ON DELETE CASCADE,
        type TEXT NOT NULL,payload TEXT NOT NULL,delivery TEXT NOT NULL,
        enqueued_seq INTEGER NOT NULL,time_created INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS session_inbox_delivery_seq ON session_inbox(session_id,delivery,enqueued_seq);
      CREATE UNIQUE INDEX IF NOT EXISTS session_inbox_session_seq ON session_inbox(session_id,enqueued_seq);
      CREATE TABLE IF NOT EXISTS instruction_entry (
        session_id TEXT NOT NULL REFERENCES session_v2(id) ON DELETE CASCADE,
        key TEXT NOT NULL,value TEXT NOT NULL,removed INTEGER NOT NULL DEFAULT 0,
        time_created INTEGER NOT NULL,time_updated INTEGER NOT NULL,PRIMARY KEY(session_id,key)
      );
      CREATE TABLE IF NOT EXISTS instruction_blob(hash TEXT PRIMARY KEY,value TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS instruction_state (
        session_id TEXT PRIMARY KEY REFERENCES session_v2(id) ON DELETE CASCADE,
        epoch_start INTEGER NOT NULL,through_seq INTEGER NOT NULL,initial_values TEXT NOT NULL,current_values TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS blob (
        hash TEXT PRIMARY KEY,mime TEXT NOT NULL,bytes INTEGER NOT NULL,width INTEGER,height INTEGER,
        data BLOB NOT NULL,time_created INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS blob_ref (
        session_id TEXT NOT NULL,message_id TEXT NOT NULL,hash TEXT NOT NULL REFERENCES blob(hash),
        seq INTEGER NOT NULL,PRIMARY KEY(session_id,message_id,hash)
      );
      CREATE INDEX IF NOT EXISTS blob_ref_hash ON blob_ref(hash);
      CREATE INDEX IF NOT EXISTS blob_ref_session_seq ON blob_ref(session_id,seq);
    ''');
  }
  final TracedDatabase db;
  List<Json> publishAll(List<Json> values, {bool persist = false,
      void Function()? commit, void Function(Json)? receive, String? owner}) {
    db.execute('BEGIN IMMEDIATE');
    late List<Json> events;
    try {
      events = applyEvents(values,persist:persist,owner:owner);
      commit?.call();
      db.execute('COMMIT');
    } catch (_) { db.execute('ROLLBACK'); rethrow; }
    for (final event in events) { receive?.call(event); }
    return events;
  }
  List<Json> applyEvents(List<Json> values,{bool persist = false,String? owner}) {
    final next = <String,int>{}, result = <Json>[];
    for (final value in values) {
      final data = jsonObject(value['data']);
      final aggregate = value['durable']?['aggregateID'] as String? ?? data['sessionID'] as String;
      if (!next.containsKey(aggregate)) {
        final row = db.select('SELECT seq,owner_id FROM event_sequence WHERE aggregate_id IS ?', [aggregate]).firstOrNull;
        if (row?['owner_id'] != null && row!['owner_id'] != owner) throw StateError('Aggregate owned by another writer');
        next[aggregate] = (row?['seq'] as int? ?? -1)+1;
        db.execute('INSERT OR IGNORE INTO event_sequence(aggregate_id,seq,owner_id) VALUES (?,-1,?)',[aggregate,owner]);
      }
      final seq = next[aggregate]!;
      next[aggregate] = seq+1;
      final event = {...value,'durable':{'aggregateID':aggregate,'seq':seq,'version':value['durable']?['version'] ?? 1}};
      project(event);
      result.add(event);
      if (persist) db.execute('INSERT INTO event(id,aggregate_id,seq,created,type,data) VALUES (?,?,?,?,?,?)',
        [event['id'],aggregate,seq,event['created'],'${event['type']}.${event['durable']['version']}',jsonEncode(data)]);
    }
    for (final entry in next.entries) {
      db.execute('UPDATE event_sequence SET seq = ? WHERE aggregate_id IS ?', [entry.value-1,entry.key]);
    }
    return result;
  }
  Json? message(String id) {
    final row = db.select('SELECT * FROM session_message WHERE id IS ?', [id]).firstOrNull;
    if (row == null) return null;
    final data = jsonObject(jsonDecode(row['data'] as String));
    if (row['type'] == 'assistant') {
      final parts = db.select('SELECT data FROM session_part WHERE message_id IS ? ORDER BY ordinal',[id]);
      if (parts.isNotEmpty) data['content'] = [for (final part in parts)jsonDecode(part['data'] as String)];
    }
    return {'id':id,'type':row['type'],...data};
  }
  void writeMessage(String sessionID, Json message, int seq, int now,{bool create = false}) {
    final id = message['id'], type = message['type'];
    final old = db.select('SELECT type,seq FROM session_message WHERE id IS ?', [id]).firstOrNull;
    if (create && old != null) throw StateError('Distinct creator events reuse projected message ID $id');
    final data = {...message}..remove('id')..remove('type');
    final parts = type == 'assistant' && old != null
      ? db.select('SELECT * FROM session_part WHERE message_id IS ? ORDER BY ordinal',[id]).toList() : [];
    final content = data['content'] as List? ?? [];
    if (parts.isNotEmpty) data['content'] = [];
    db.execute('''INSERT INTO session_message VALUES (?,?,?,?,?,?,?)
      ON CONFLICT(id) DO UPDATE SET type=excluded.type,time_created=excluded.time_created,
      time_updated=excluded.time_updated,data=excluded.data''',
      [id,sessionID,type,seq,message['time']?['created'] ?? now,now,jsonEncode(data)]);
    if (parts.isEmpty) return;
    for (final (ordinal,part) in content.indexed) {
      final encoded = jsonEncode(part);
      if (ordinal < parts.length && parts[ordinal]['data'] == encoded) continue;
      db.execute('''INSERT INTO session_part VALUES (?,?,?,?,?,?,?,?)
        ON CONFLICT(message_id,ordinal) DO UPDATE SET type=excluded.type,call_id=excluded.call_id,
        time_updated=excluded.time_updated,data=excluded.data''',
        [id,sessionID,ordinal,part['type'],part['type'] == 'tool' ? part['id'] : null,now,now,encoded]);
    }
    db.execute('DELETE FROM session_part WHERE message_id IS ? AND ordinal >= ?',[id,content.length]);
  }
  void project(Json event) {
    final data = jsonObject(event['data']), sessionID = data['sessionID'] as String;
    final type = event['type'] as String, now = event['created'] as int;
    final seq = event['durable']['seq'] as int;
    if (type == 'session.created') {
      db.execute('''INSERT INTO session_v2(id,project_id,slug,directory,title,version,model,metadata,time_created,time_updated)
        VALUES (?,?,?,?,?,?,?,?,?,?)''',
        [sessionID,data['projectID'],data['slug'],data['location']?['directory'] ?? '',data['title'] ?? '',
          data['version'] ?? '1',jsonEncode(data['model']),jsonEncode(data['metadata'] ?? {}),now,now]);
      return;
    }
    if (!type.startsWith('session.')) return;
    if (db.select('SELECT 1 FROM session_v2 WHERE id IS ?', [sessionID]).isEmpty) throw StateError('Session does not exist');
    final messages = <String,Json>{}, inbox = <String,dynamic>{};
    for (final row in db.select('''SELECT id FROM session_message WHERE session_id IS ?
      AND (id IS ? OR (type IS 'assistant' AND json_extract(data,'\$.time.completed') IS NULL)
        OR (type IS 'compaction' AND json_extract(data,'\$.status') IS 'running')) ORDER BY seq''',
      [sessionID,data['assistantMessageID']])) {
      messages[row['id'] as String] = message(row['id'] as String)!;
    }
    if (type.startsWith('session.inbox.')) {
      final id = data['inboxID'];
      if (type == 'session.inbox.enqueued') {
        final item = jsonObject(data['item']);
        // Upstream inbox payload is a tagged user payload. Happen's converter
        // supplies the flattened equivalent at this boundary.
        final payload = item['payload'] is Map ? jsonObject(item['payload']) : item;
        db.execute('INSERT INTO session_inbox VALUES (?,?,?,?,?,?,?)',
          [id,sessionID,item['type'],jsonEncode(payload),item['delivery'],seq,now]);
        return;
      }
      final pending = db.select('SELECT * FROM session_inbox WHERE id IS ?', [id]).firstOrNull;
      if (pending != null) inbox[id as String] = {
        ...jsonObject(jsonDecode(pending['payload'] as String)),'created':pending['time_created'],'seq':pending['enqueued_seq']};
      if (type == 'session.inbox.delivery.changed') {
        db.execute('UPDATE session_inbox SET delivery = ? WHERE id IS ?', [data['delivery'],id]);
      } else { db.execute('DELETE FROM session_inbox WHERE id IS ?', [id]); }
    }
    final before = {for(final entry in messages.entries)entry.key:jsonDecode(jsonEncode(entry.value))};
    final changed = applySessionEvent(messages,
      type == 'session.step.failed' ? {...event,'type':'session.step.ended'} : event,inbox);
    for (var value in changed) {
      final old = before[value['id']] as Json?;
      final creator = {'session.synthetic','session.model.selected','session.instructions.updated','session.inbox.delivered'}.contains(type) ||
        (type == 'session.step.started' && data['assistantMessageID'] == value['id']);
      if (creator && db.select('SELECT 1 FROM session_message WHERE id IS ?', [value['id']]).isNotEmpty) {
        throw StateError('Distinct creator events reuse projected message ID ${value['id']}');
      }
      if (type.startsWith('session.tool.') && old != null) {
        final prior = (old['content'] as List? ?? []).where((p)=>p['id'] == data['id']).firstOrNull;
        value = {...value,'content':[for(final part in value['content'] as List)
          if(part['id'] == data['id'] && prior?['native'] != null)
            {...jsonObject(part),'native':{...jsonObject(prior['native']),...jsonObject(data['native'] ?? {})}}
          else part]};
      }
      if (type == 'session.step.ended' || type == 'session.step.failed') {
        value = {...value,for(final key in ['finish','rawFinish','native','cost','tokens','error'])
          if(data.containsKey(key))key:data[key],
          if(data['snapshot'] != null)'snapshot':{'end':data['snapshot'],'files':data['files'] ?? []}};
      }
      writeMessage(sessionID,value,value['metadata']?['seq'] as int? ?? seq,now);
    }
    if (type.startsWith('session.execution.')) {
      if (type == 'session.execution.started') {
        db.execute('UPDATE session_v2 SET time_busy = ?,time_updated = ? WHERE id IS ?', [now,now,sessionID]);
      } else {
        final previous = db.select('SELECT time_idle FROM session_v2 WHERE id IS ?', [sessionID]).single['time_idle'] as int?;
        final idle = previous != null && previous >= now ? previous+1 : now;
        db.execute('UPDATE session_v2 SET time_idle = ?,idle_outcome = ?,time_updated = ? WHERE id IS ?',
          [idle,type.split('.').last,now,sessionID]);
      }
    } else if (type.startsWith('session.step.')) {
      db.execute('UPDATE session_v2 SET time_updated = ? WHERE id IS ?',[now,sessionID]);
    }
  }
}
