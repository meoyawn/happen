part of '../storage.dart';
const architecture='opencode';
extension _NativeSession on TaskStore {
  void initializeNative() {native=OpenCodeSqlite(db);}
  void prepareNative() {}
  List<Json> nativeContext({required int after}) {
    final rows=db.select(r"""SELECT json_extract(segment.value,'$.items') AS items
      FROM session_message,json_each(session_message.data,'$.metadata.happenSegments') segment
      WHERE json_extract(segment.value,'$.seq') >= ?
      ORDER BY json_extract(segment.value,'$.seq')""",[after]);
    return [for(final row in rows)...(jsonDecode(row['items'] as String) as List).map(jsonObject)];
  }
  void persistNative(List<Json> records,Json changes,Json next) {
    final operations=<({Json event,Json? record})>[];
    for(final record in records) {
      final events=(record['session_events'] as List).map(jsonObject).toList(),items=contextItems(record);
      if(events.isEmpty && items.isNotEmpty) {
        events.add({'id':'evt_${record['id']}:context','created':DateTime.parse(record['created_at'] as String).millisecondsSinceEpoch,
          'type':'session.synthetic','data':{'sessionID':taskId,'text':[
            for(final item in items)for(final part in item['content'] as List? ?? [])if(part['type'] == 'text')part['text']],
            'description':'context'}});
        events.last['data']['text']=(events.last['data']['text'] as List).join('\n');
      }
      for(final (i,event) in events.indexed) {operations.add((event:event,record:i == events.length-1 && items.isNotEmpty ? record:null));}
    }
    if(operations.isEmpty) {
      db.execute('BEGIN IMMEDIATE');
      try {persistRuntime(next,changes);db.execute('COMMIT');}catch(_) {db.execute('ROLLBACK');rethrow;}
      return;
    }
    for(final (index,operation) in operations.indexed) {
      // The upstream runner publishes tool input, call and result as separate
      // durable events. Only its explicit publishAll path shares a transaction.
      traceSync('storage.native.publish',() {
        native.publishAll([operation.event],commit:() {
          if(operation.record case final Json record) {
            final event=operation.event,data=jsonObject(event['data']);
            final id=data['assistantMessageID'] != null ? data['assistantMessageID']:
              event['type'] == 'session.inbox.delivered' ? data['inboxID']:sessionMessageID(event['id'] as String);
            final message=native.message(id as String);
            if(message == null)throw StateError('Missing native context owner $id');
            final stored={...message,'metadata':{...jsonObject(message['metadata'] ?? {}),
              'happenSegments':[...message['metadata']?['happenSegments'] as List? ?? [],
                {'seq':record['seq'],'items':contextItems(record)}]}};
            final row=db.select('SELECT seq FROM session_message WHERE id IS ?',[id]).single;
            native.writeMessage(taskId,stored,row['seq'] as int,event['created'] as int);
          }
          if(index == operations.length-1)persistRuntime(next,changes);
        });
      },category:'storage',attributes:{'storage.event':operation.event['type']});
    }
  }
}
