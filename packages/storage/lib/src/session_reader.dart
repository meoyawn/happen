import 'dart:convert';
import 'dart:io';

import 'package:protocol/protocol.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:telemetry/telemetry.dart';

Future<Json> readSession(String directory,String sessionID,String method,Json params,
    {required CancellationToken cancellation}) async {
  cancellation.throwIfCancelled();validateTaskId(sessionID);
  final carrier=currentTrace?.carrier();
  return CancellableIsolate.run(() => withTrace(traceContextFrom(carrier,service:'storage'),() {
    final db=openTracedDatabase('$directory/tasks/$sessionID/history.sqlite',mode:OpenMode.readOnly);
    try {db.execute('BEGIN');return readStoredSession(db,method,params);}
    finally {db.close();}
  }),cancellation);
}
Json readStoredSession(TracedDatabase db,String method,Json params) {
  final row=db.select('SELECT data FROM happen_runtime').firstOrNull;
  final state=row == null ? <String,dynamic>{}:jsonObject(jsonDecode(row['data'] as String));
  final pending=jsonObject(state['pendingInputs'] ?? {}).values.toList();
  if(method == 'session.inbox')return {'data':pending};
  // Desktop conversation projection is deliberately outside these experiments.
  throw UnsupportedError('$method is outside this CLI storage experiment');
}
Future<Json> listSessions(String directory,Json params,{required CancellationToken cancellation}) async {
  cancellation.throwIfCancelled();
  final folder=Directory('$directory/tasks');
  if(!folder.existsSync())return {'data':<Json>[]};
  final data=<Json>[];
  await for(final entry in folder.list()) {
    cancellation.throwIfCancelled();
    if(entry is! Directory || !File('${entry.path}/history.sqlite').existsSync())continue;
    final db=openTracedDatabase('${entry.path}/history.sqlite',mode:OpenMode.readOnly);
    try {
      final meta={for(final row in db.select('SELECT key,value FROM metadata'))row['key'] as String:jsonDecode(row['value'] as String)};
      data.add({'id':entry.uri.pathSegments.where((v)=>v.isNotEmpty).last,'title':meta['title'],'config':meta['config']});
    } finally {db.close();}
  }
  return {'data':data};
}
