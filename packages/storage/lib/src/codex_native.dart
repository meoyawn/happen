// Port of Codex rollout recorder and thread history materializer, f05aa41d.
// Each RolloutLine is a separate SQLite row; byte offsets refer to its exact
// JSONL serialization. Canonical COMMIT always precedes projection COMMIT.
import 'dart:convert';
import 'dart:developer' show log;

import 'package:protocol/protocol.dart';
import 'package:telemetry/telemetry.dart';

class CodexSqlite {
  CodexSqlite(this.db,this.threadID) {
    db.execute(r'''
      CREATE TABLE IF NOT EXISTS rollout_lines (
        ordinal INTEGER PRIMARY KEY,timestamp TEXT NOT NULL,line TEXT NOT NULL,
        byte_offset INTEGER NOT NULL,byte_length INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS thread_turns (
        thread_id TEXT NOT NULL,turn_id TEXT NOT NULL,rollout_ordinal INTEGER NOT NULL,
        status TEXT NOT NULL,error_json TEXT,started_at INTEGER,completed_at INTEGER,duration_ms INTEGER,
        first_user_item_id TEXT,final_agent_item_id TEXT,rollout_byte_offset INTEGER,
        rollout_end_ordinal INTEGER,rollout_end_byte_offset INTEGER,root_turn_id TEXT,
        PRIMARY KEY(thread_id,turn_id)
      );
      CREATE UNIQUE INDEX IF NOT EXISTS idx_thread_turns_page ON thread_turns(thread_id,rollout_ordinal);
      CREATE INDEX IF NOT EXISTS idx_thread_turns_end_page ON thread_turns(thread_id,rollout_end_ordinal,turn_id)
        WHERE rollout_end_ordinal IS NOT NULL;
      CREATE TABLE IF NOT EXISTS thread_items (
        thread_id TEXT NOT NULL,turn_id TEXT NOT NULL,item_id TEXT NOT NULL,rollout_ordinal INTEGER NOT NULL,
        created_at_ms INTEGER NOT NULL,item_json TEXT NOT NULL,item_type TEXT NOT NULL DEFAULT '',
        updated_at_ordinal INTEGER NOT NULL DEFAULT 0,started_at_ms INTEGER,completed_at_ms INTEGER,
        PRIMARY KEY(thread_id,turn_id,item_id)
      );
      CREATE UNIQUE INDEX IF NOT EXISTS idx_thread_items_page ON thread_items(thread_id,rollout_ordinal);
      CREATE INDEX IF NOT EXISTS idx_thread_items_by_turn_page ON thread_items(thread_id,turn_id,rollout_ordinal);
      CREATE INDEX IF NOT EXISTS idx_thread_items_updated_page ON thread_items(thread_id,updated_at_ordinal);
      CREATE INDEX IF NOT EXISTS idx_thread_items_by_turn_updated_page ON thread_items(thread_id,turn_id,updated_at_ordinal);
      CREATE INDEX IF NOT EXISTS idx_thread_items_user_messages ON thread_items(thread_id,rollout_ordinal)
        WHERE item_type IS 'userMessage';
      CREATE TABLE IF NOT EXISTS thread_history_projection_state (
        thread_id TEXT PRIMARY KEY,next_rollout_byte_offset INTEGER NOT NULL,next_rollout_ordinal INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS thread_realtime_items (
        thread_id TEXT NOT NULL,item_id TEXT NOT NULL,rollout_ordinal INTEGER NOT NULL,
        created_at_ms INTEGER NOT NULL,item_type TEXT NOT NULL,item_json TEXT NOT NULL,
        PRIMARY KEY(thread_id,item_id)
      );
      CREATE UNIQUE INDEX IF NOT EXISTS idx_thread_realtime_items_page ON thread_realtime_items(thread_id,rollout_ordinal);
      CREATE INDEX IF NOT EXISTS idx_thread_realtime_items_boundary ON thread_realtime_items(thread_id,rollout_ordinal)
        WHERE item_type IN ('realtime_session_started','realtime_session_closed');
      CREATE TRIGGER IF NOT EXISTS thread_realtime_items_projection_cleanup
        AFTER DELETE ON thread_history_projection_state BEGIN
          DELETE FROM thread_realtime_items WHERE thread_id IS OLD.thread_id;
        END;
    ''');
  }
  final TracedDatabase db;
  final String threadID;
  void append(List<Json> items,{String? timestamp}) {
    items=items.where(retainedCodexItem).toList();
    if(items.isEmpty)return;
    db.execute('BEGIN');
    try { record(items,timestamp:timestamp); db.execute('COMMIT'); }
    catch (_) { db.execute('ROLLBACK'); rethrow; }
    projectAfterCanonicalCommit();
  }
  void record(List<Json> items,{String? timestamp}) {
    final last = db.select('SELECT ordinal,byte_offset,byte_length FROM rollout_lines ORDER BY ordinal DESC LIMIT 1').firstOrNull;
    var ordinal = (last?['ordinal'] as int? ?? -1)+1;
    var offset = (last?['byte_offset'] as int? ?? 0)+(last?['byte_length'] as int? ?? 0);
    final now = timestamp ?? DateTime.now().toUtc().toIso8601String();
    for (var item in items) {
      if(!retainedCodexItem(item))continue;
      item = persistedCodexItem(item);
      if (ordinal < 0 || ordinal == 9223372036854775807) throw StateError('Rollout ordinal exceeds SQLite integer range');
      final line = jsonEncode({'timestamp':now,'ordinal':ordinal,...item});
      final length = utf8.encode(line).length+1;
      db.execute('INSERT INTO rollout_lines(ordinal,timestamp,line,byte_offset,byte_length) VALUES (?,?,?,?,?)',[ordinal,now,line,offset,length]);
      ordinal++; offset += length;
    }
  }
  bool projectAfterCanonicalCommit() {
    try { catchUp(); return true; }
    catch (error,stack) {
      log('Canonical rollout is durable; thread history projection will retry.',
        name:'happen.storage.codex',error:error,stackTrace:stack);
      return false;
    }
  }
  void catchUp() => traceSync('storage.native.projection',() {
    while (true) {
      final state = db.select('SELECT * FROM thread_history_projection_state WHERE thread_id IS ?', [threadID]).firstOrNull;
      final next = state?['next_rollout_ordinal'] as int? ?? 0;
      final offset = state?['next_rollout_byte_offset'] as int? ?? 0;
      // Read the bounded suffix before acquiring the SQLite writer, as upstream.
      final candidates = db.select('SELECT * FROM rollout_lines WHERE ordinal >= ? ORDER BY ordinal LIMIT 256',[next]);
      if (candidates.isEmpty) return;
      final rows = <dynamic>[];
      var bytes = 0;
      for (final row in candidates) {
        if (rows.isNotEmpty && bytes+(row['byte_length'] as int) > 1024*1024) break;
        rows.add(row); bytes += row['byte_length'] as int;
      }
      db.execute('BEGIN IMMEDIATE');
      try {
        final current = db.select('SELECT * FROM thread_history_projection_state WHERE thread_id IS ?', [threadID]).firstOrNull;
        if ((current?['next_rollout_ordinal'] ?? 0) != next ||
            (current?['next_rollout_byte_offset'] ?? 0) != offset) throw StateError('Projection checkpoint changed');
        var expected = next, end = offset;
        for (final row in rows) {
          if (row['ordinal'] != expected || row['byte_offset'] != end) throw StateError('Rollout position gap');
          final line = jsonObject(jsonDecode(row['line'] as String));
          _projectLine(line,row['byte_offset'] as int,(row['byte_offset'] as int)+(row['byte_length'] as int));
          expected++; end += row['byte_length'] as int;
        }
        db.execute('''INSERT INTO thread_history_projection_state VALUES (?,?,?)
          ON CONFLICT(thread_id) DO UPDATE SET next_rollout_byte_offset=excluded.next_rollout_byte_offset,
          next_rollout_ordinal=excluded.next_rollout_ordinal''',[threadID,end,expected]);
        db.execute('COMMIT');
      } catch (_) { db.execute('ROLLBACK'); rethrow; }
    }
  },category:'storage',attributes:{'storage.architecture':'codex','storage.phase':'projection'});

  void _projectLine(Json line,int startOffset,int endOffset) {
    final ordinal = line['ordinal'] as int;
    final timestamp = DateTime.tryParse(line['timestamp'] as String)?.millisecondsSinceEpoch;
    if (line['type'] == 'realtime_item') {
      final item = jsonObject(line['payload']);
      db.execute('''INSERT INTO thread_realtime_items VALUES (?,?,?,?,?,?)
        ON CONFLICT(thread_id,item_id) DO NOTHING''',
        [threadID,item['id'],ordinal,timestamp,item['type'],jsonEncode(item)]);
      return;
    }
    if (line['type'] != 'event_msg') return;
    final event = jsonObject(line['payload']), type = event['type'];
    final turn = event['turn_id'] as String?;
    if (turn == null) return;
    if (type == 'task_started' || type == 'task_complete' || type == 'turn_aborted') {
      final completed = type != 'task_started';
      final old = db.select('SELECT * FROM thread_turns WHERE thread_id IS ? AND turn_id IS ?', [threadID,turn]).firstOrNull;
      db.execute('''INSERT INTO thread_turns(thread_id,turn_id,root_turn_id,rollout_ordinal,rollout_byte_offset,
        rollout_end_ordinal,rollout_end_byte_offset,status,error_json,started_at,completed_at,duration_ms)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(thread_id,turn_id) DO UPDATE SET
          root_turn_id=coalesce(thread_turns.root_turn_id,excluded.root_turn_id),
          rollout_end_ordinal=excluded.rollout_end_ordinal,rollout_end_byte_offset=excluded.rollout_end_byte_offset,
          status=excluded.status,error_json=excluded.error_json,started_at=excluded.started_at,
          completed_at=excluded.completed_at,duration_ms=excluded.duration_ms
        WHERE thread_turns.rollout_end_ordinal IS NULL AND thread_turns.status IS 'inProgress' ''',
        [threadID,turn,event['root_turn_id'],ordinal,startOffset,completed ? ordinal : null,completed ? endOffset : null,
          completed ? (type == 'turn_aborted' ? 'interrupted':event['error'] != null ? 'failed':'completed'):'inProgress',
          event['error'] == null ? null : jsonEncode(event['error']),
          event['started_at'] ?? old?['started_at'],event['completed_at'],event['duration_ms']]);
      _summarize(turn,ordinal);
    }
    // Modern Codex persists completed TurnItems. Transient ItemStarted and
    // output deltas are not materialized as durable thread_items.
    if (type != 'item_completed') return;
    final item = projectedCodexItem(jsonObject(event['item']));
    final started = event['started_at_ms'] as int?;
    final completed = (event['completed_at_ms'] as int? ?? 0) == 0 ? null : event['completed_at_ms'];
    final created = started ?? timestamp;
    if (created == null) throw StateError('Missing item creation timestamp');
    db.execute('''INSERT INTO thread_items(thread_id,turn_id,item_id,rollout_ordinal,updated_at_ordinal,
      created_at_ms,started_at_ms,completed_at_ms,item_type,item_json) VALUES (?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(thread_id,turn_id,item_id) DO UPDATE SET
        updated_at_ordinal=excluded.updated_at_ordinal,
        started_at_ms=coalesce(thread_items.started_at_ms,excluded.started_at_ms),
        completed_at_ms=coalesce(thread_items.completed_at_ms,excluded.completed_at_ms),
        item_type=excluded.item_type,item_json=excluded.item_json''',
      [threadID,turn,item['id'],ordinal,ordinal,created,started,completed,item['type'],jsonEncode(item)]);
    _summarize(turn,ordinal);
  }
  void _summarize(String turn,int ordinal) {
    db.execute(r'''UPDATE thread_turns SET
      first_user_item_id=coalesce(first_user_item_id,(SELECT item_id FROM thread_items
        WHERE thread_id IS ? AND turn_id IS ? AND item_type IS 'userMessage' ORDER BY rollout_ordinal LIMIT 1)),
      final_agent_item_id=coalesce((SELECT item_id FROM thread_items
        WHERE thread_id IS ? AND turn_id IS ? AND item_type IS 'agentMessage'
        AND json_extract(item_json,'$.phase') IS 'final_answer' ORDER BY rollout_ordinal DESC LIMIT 1),
        CASE WHEN status IN ('completed','interrupted','failed') THEN
          (SELECT item_id FROM thread_items WHERE thread_id IS ? AND turn_id IS ?
            AND item_type IS 'agentMessage' AND json_extract(item_json,'$.phase') IS NULL
            ORDER BY rollout_ordinal DESC LIMIT 1) END,final_agent_item_id)
      WHERE thread_id IS ? AND turn_id IS ? AND (rollout_end_ordinal IS ? OR status IS 'inProgress')''',
      [threadID,turn,threadID,turn,threadID,turn,threadID,turn,ordinal]);
  }
  List<Json> items({String? turn,int after = -1,int? updatedAfter,int limit = 100}) => [
    for (final row in db.select('''SELECT * FROM thread_items WHERE thread_id IS ?
      AND (? IS NULL OR turn_id IS ?) AND rollout_ordinal > ?
      AND (? IS NULL OR updated_at_ordinal > ?) ORDER BY rollout_ordinal LIMIT ?''',
      [threadID,turn,turn,after,updatedAfter,updatedAfter,limit]))
      {...row,'item':jsonDecode(row['item_json'] as String)},
  ];
}

bool retainedCodexItem(Json item) {
  if(item['type'] == 'event_msg') {
    return const {
      'item_completed','token_count','thread_goal_updated','thread_rolled_back',
      'turn_aborted','task_started','task_complete','thread_settings_applied',
    }.contains(item['payload']?['type']);
  }
  if(item['type'] == 'response_item') {
    return const {
      'additional_tools','message','agent_message','reasoning','local_shell_call',
      'function_call','tool_search_call','function_call_output','tool_search_output',
      'custom_tool_call','custom_tool_call_output','web_search_call','image_generation_call',
      'configuration_update','compaction','context_compaction',
    }.contains(item['payload']?['type']);
  }
  return const {
    'session_meta','realtime_item','compacted','turn_context','token_usage_record',
    'world_state','retained_context','security_risk_score','dynamic_tools_updated',
    'inter_agent_communication','inter_agent_communication_metadata',
  }.contains(item['type']);
}

Json projectedCodexItem(Json item) {
  final type=requiredString(item,'type');
  switch(type) {
    case 'UserMessage':
      return {'type':'userMessage','id':item['id'],'clientId':item['client_id'],'content':item['content']};
    case 'AgentMessage':
      return {'type':'agentMessage','id':item['id'],'text':(item['content'] as List).map((p)=>p['text']).join(),
        'phase':item['phase'],'memoryCitation':item['memory_citation'],'delivery':item['delivery'],'questions':item['questions']};
    case 'Reasoning':
      return {'type':'reasoning','id':item['id'],'summary':item['summary_text'],'content':item['raw_content'] ?? []};
    case 'McpToolCall':
      final result=item['result'] as Json?,duration=item['duration'] as Json?;
      return {'type':'mcpToolCall','id':item['id'],'server':item['server'],'tool':item['tool'],
        'status':item['status'],'arguments':item['arguments'],'appContext':item['connectorId'] == null ? null:{
          'connectorId':item['connectorId'],'linkId':item['linkId'],'resourceUri':item['mcpAppResourceUri'],
          'appName':item['appName'],'actionName':item['actionName']},
        'mcpAppResourceUri':item['mcpAppResourceUri'],'mcpAppUi':item['mcpAppUi'],
        'pluginId':item['pluginId'],'readOnlyHint':item['readOnlyHint'],
        'result':result == null ? null:{'content':result['content'],'structuredContent':result['structuredContent'],'_meta':result['_meta']},
        'error':item['error'],'durationMs':duration == null ? null:
          (duration['secs'] as int)*1000+(duration['nanos'] as int)~/1000000};
    default: throw FormatException('Unsupported canonical TurnItem $type');
  }
}

// rollout/policy.rs truncates oversized MCP results before the recorder, so
// canonical and projected history share the same bounded persisted value.
Json persistedCodexItem(Json item) {
  if(item['type'] != 'event_msg' || item['payload']?['type'] != 'item_completed' ||
      item['payload']?['item']?['type'] != 'McpToolCall' || item['payload']?['item']?['result'] == null)return item;
  final call=jsonObject(item['payload']['item']),result=jsonObject(call['result']);
  final serialized=jsonEncode(result),bytes=utf8.encode(serialized);
  const max=64*1024;
  if(bytes.length <= max)return item;
  var budget=max;
  while(true) {
    final preview=budget == 0 ? '':_middlePreview(serialized,budget);
    final truncated=<String,dynamic>{'content':[{'type':'text','text':preview}],
      if(result.containsKey('isError'))'isError':result['isError']};
    final length=utf8.encode(jsonEncode(truncated)).length;
    if(length <= max || budget == 0)return {...item,'payload':{
      ...jsonObject(item['payload']),'item':{...call,'result':truncated}}};
    final scaled=budget*max~/length;
    budget=scaled < budget ? scaled:budget-1;
  }
}
String _middlePreview(String text,int budget) {
  final bytes=utf8.encode(text);
  if(bytes.length <= budget)return text;
  var left=budget~/2,right=bytes.length-(budget-budget~/2);
  while(left > 0 && (bytes[left]&0xc0) == 0x80) {left--;}
  while(right < bytes.length && (bytes[right]&0xc0) == 0x80) {right++;}
  final removed=utf8.decode(bytes.sublist(left,right)).runes.length;
  return '${utf8.decode(bytes.sublist(0,left))}…$removed chars truncated…${utf8.decode(bytes.sublist(right))}';
}
