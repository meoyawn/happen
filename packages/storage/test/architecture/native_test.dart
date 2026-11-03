// Adapted from OpenCode 3ba597f7 core/test/{bus,bus-unpersisted,session-projector}.test.ts.
import 'dart:convert';
import 'dart:io';

import 'package:protocol/protocol.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:storage/src/opencode_native.dart';
import 'package:telemetry/telemetry.dart';
import 'package:test/test.dart';

class Counted {
  static int encodes=0;
  Object toJson() {encodes++; return 'counted';}
}
void main() {
  late Directory temp;
  late TracedDatabase db;
  late OpenCodeSqlite store;
  var counter=0;
  Json event(String type,Json data,{int created = 0,String? id}) => {
    'id':id ?? 'evt_${counter++}','created':created,'type':type,'data':{'sessionID':'ses_test',...data}};
  void publish(String type,Json data,{int created = 0}) {
    store.publishAll([event(type,data,created:created)],persist:true);
  }
  void seed() => publish('session.created',{'projectID':'project','slug':'test','location':{'directory':'/project'},'model':{'id':'model','providerID':'provider'}});
  void step(String id,{int created = 0}) =>
      publish('session.step.started',{'assistantMessageID':id,'agent':'build','model':{'id':'model'},'started':created},created:created);
  setUp(() {
    temp=Directory.systemTemp.createTempSync('happen-opencode-contract-');
    db=openTracedDatabase('${temp.path}/history.sqlite');
    db.execute('PRAGMA journal_mode=WAL'); db.execute('PRAGMA foreign_keys=ON');
    store=OpenCodeSqlite(db); counter=0;
  });
  tearDown(() {db.close();temp.deleteSync(recursive:true);});

  test('bus-unpersisted: does not encode payloads it does not store',() {
    Counted.encodes=0;
    final first=store.publishAll([event('test.counted',{'text':Counted()})]);
    store.publishAll([event('test.counted',{'text':Counted()}),event('test.counted',{'text':Counted()})]);
    expect(first.single['durable']['seq'],0); expect(Counted.encodes,0);
    expect(db.select('SELECT * FROM event'),isEmpty);
    expect(db.select('SELECT seq FROM event_sequence').single['seq'],2);
  });
  test('bus: persistence is opt in and publishAll allocates contiguous aggregate sequences',() {
    store.publishAll([event('test.counted',{'text':'one'}),event('test.counted',{'text':'two'})],persist:true);
    expect(db.select('SELECT seq,type FROM event ORDER BY seq').map((r)=>[r['seq'],r['type']]),[[0,'test.counted.1'],[1,'test.counted.1']]);
  });
  test('bus: publish notifications occur only after the durable transaction commits',() {
    final reader=sqlite3.open('${temp.path}/history.sqlite',mode:OpenMode.readOnly);
    try {
      var notifications=0;
      store.publishAll([event('test.counted',{'text':'one'}),event('test.counted',{'text':'two'})],persist:true,
        receive:(e) {
          notifications++; expect(reader.select('SELECT count(*) AS n FROM event').single['n'],2);
          expect(e['durable']['seq'],notifications-1);
        });
      expect(notifications,2);
    } finally {reader.close();}
  });
  test('bus: projector failure rolls back all payloads, projections and sequence allocation',() {
    seed();
    expect(()=>store.publishAll([
      event('session.synthetic',{'text':'must roll back'}),
      event('session.step.started',{'assistantMessageID':null,'agent':'build','model':{}}),
    ],persist:true),throwsA(anything));
    expect(db.select('SELECT * FROM session_message'),isEmpty);
    expect(db.select('SELECT seq FROM event_sequence').single['seq'],0);
    expect(db.select('SELECT * FROM event'),hasLength(1));
  });
  test('bus: operational commit callback failure rolls back and publishes nothing',() {
    var receipts=0;
    expect(()=>store.publishAll([event('test.counted',{})],persist:true,
      commit:()=>throw StateError('failed state change'),receive:(_)=>receipts++),throwsStateError);
    expect(receipts,0); expect(db.select('SELECT * FROM event_sequence'),isEmpty);
  });
  test('bus: another owner cannot advance an aggregate',() {
    store.publishAll([event('test.counted',{})],owner:'writer-a');
    expect(()=>store.publishAll([event('test.counted',{})],owner:'writer-b'),throwsStateError);
    expect(db.select('SELECT seq FROM event_sequence').single['seq'],0);
  });
  test('projector: orders projected messages and context by durable aggregate sequence',() {
    seed();
    for(final (id,text) in [('msg_first','first'),('msg_second','second')]) {
      publish('session.inbox.enqueued',{'inboxID':id,'item':{'type':'user','payload':{'text':text},'delivery':'steer'}});
      store.publishAll([event('session.inbox.delivered',{'inboxID':id},id:id == 'msg_first' ? 'evt_z':'evt_a')],persist:true);
    }
    expect(db.select('SELECT id FROM session_message ORDER BY seq').map((r)=>r['id']),['msg_first','msg_second']);
    expect(store.message('msg_first')?['text'],'first');
    expect(db.select('SELECT * FROM session_inbox'),isEmpty);
  });
  test('projector: consumes pending row and projects message at promotion',() {
    seed(); publish('session.inbox.enqueued',{'inboxID':'msg_pending','item':{'type':'user','payload':{'text':'waiting'},'delivery':'steer'}},created:7);
    expect(store.message('msg_pending'),isNull);
    publish('session.inbox.delivered',{'inboxID':'msg_pending'},created:20);
    expect(db.select('SELECT * FROM session_inbox'),isEmpty);
    expect(store.message('msg_pending')?['time']['created'],7);
    expect(store.message('msg_pending')?['text'],'waiting');
  });
  test('projector: rejects distinct creator events reusing a projected message ID',() {
    seed(); step('msg_collision');
    expect(()=>step('msg_collision'),throwsStateError);
    expect(db.select('SELECT * FROM session_message'),hasLength(1));
    expect(db.select('SELECT seq FROM event_sequence').single['seq'],1);
  });
  test('projector: fresh assistant content is inline and does not create part rows',() {
    seed(); step('msg_inline');
    publish('session.text.ended',{'assistantMessageID':'msg_inline','ordinal':0,'text':'hello'});
    final data=jsonDecode(db.select("SELECT data FROM session_message WHERE id IS 'msg_inline'").single['data'] as String);
    expect(data['content'],[{'type':'text','text':'hello'}]);
    expect(db.select('SELECT * FROM session_part'),isEmpty);
  });
  test('projector: merges tool result native data into call native data',() {
    seed(); step('msg_tools');
    for(final id in ['succeeded','failed']) {
      publish('session.tool.input.started',{'assistantMessageID':'msg_tools','id':id,'name':id});
      publish('session.tool.called',{'assistantMessageID':'msg_tools','id':id,'input':{},'executed':true,'native':{'call':id}});
      publish(id == 'succeeded' ? 'session.tool.success':'session.tool.failed',{
        'assistantMessageID':'msg_tools','id':id,'executed':true,
        if(id == 'succeeded')'content':[{'type':'text','text':'done'}],
        if(id == 'succeeded')'native':{'result':id},
        if(id == 'failed')'error':{'type':'tool.execution','message':'failed'},
      });
    }
    final content=store.message('msg_tools')!['content'] as List;
    expect(content[0]['native'],{'call':'succeeded','result':'succeeded'});
    expect(content[0]['state']['status'],'completed');
    expect(content[1]['native'],{'call':'failed'});
    expect(content[1]['state']['status'],'error');
  });
  test('projector: projects ended and failed step terminal state',() {
    seed();
    for(final failed in [false,true]) {
      final id=failed ? 'msg_failed':'msg_ended'; step(id,created:1);
      publish(failed ? 'session.step.failed':'session.step.ended',{
        'assistantMessageID':id,'finish':failed ? 'content-filter':'stop','rawFinish':'raw',
        'native':{'response':id},'snapshot':'snap','files':['a.dart'],
        if(failed)'error':{'type':'provider.invalid-request','message':'failed'},
        if(!failed)'cost':1,
      },created:9);
      expect(store.message(id)?['finish'],failed ? 'content-filter':'stop');
      expect(store.message(id)?['time']['completed'],9);
      expect(store.message(id)?['native'],{'response':id});
      expect(store.message(id)?['snapshot'],{'end':'snap','files':['a.dart']});
    }
  });
  test('projector: bumps session time_updated on step lifecycle events',() {
    seed(); step('msg_time',created:5);
    expect(db.select('SELECT time_updated FROM session_v2').single['time_updated'],5);
    publish('session.step.ended',{'assistantMessageID':'msg_time','finish':'stop'},created:9);
    expect(db.select('SELECT time_updated FROM session_v2').single['time_updated'],9);
  });
  test('projector: keeps projecting existing normalized parts and updates only changed parts',() {
    seed(); step('msg_parts');
    db.execute('INSERT INTO session_part VALUES (?,?,?,?,?,?,?,?)',[
      'msg_parts','ses_test',0,'text',null,1,1,jsonEncode({'type':'text','text':'before rollback'})]);
    db.execute('INSERT INTO session_part VALUES (?,?,?,?,?,?,?,?)',[
      'msg_parts','ses_test',1,'tool','call_a',1,1,jsonEncode({
        'type':'tool','id':'call_a','name':'read','executed':true,'time':{'created':1,'ran':1},
        'state':{'status':'running','input':{'path':'a.dart'},'metadata':{}}})]);
    publish('session.tool.success',{'assistantMessageID':'msg_parts','id':'call_a','executed':true,'content':[{'type':'text','text':'export {}'}]},created:5);
    publish('session.text.ended',{'assistantMessageID':'msg_parts','ordinal':2,'text':'after rollback'},created:5);
    publish('session.tool.input.started',{'assistantMessageID':'msg_parts','id':'call_b','name':'grep'},created:5);
    expect((store.message('msg_parts')!['content'] as List).map((p)=>p['type']),['text','tool','text','tool']);
    expect(db.select('SELECT time_updated FROM session_part ORDER BY ordinal').map((r)=>r['time_updated']),[1,5,5,5]);
    final row=jsonDecode(db.select("SELECT data FROM session_message WHERE id IS 'msg_parts'").single['data'] as String);
    expect(row['content'],isEmpty);
  });
  test('projector: idle timestamps advance monotonically for the same millisecond',() {
    seed(); publish('session.execution.succeeded',{},created:7); publish('session.execution.succeeded',{},created:7);
    expect(db.select('SELECT time_idle FROM session_v2').single['time_idle'],8);
  });
  test('bus and inline projections survive reopen with next aggregate sequence intact',() {
    seed(); step('msg_reopen'); publish('session.text.ended',{'assistantMessageID':'msg_reopen','ordinal':0,'text':'durable'});
    db.close(); db=openTracedDatabase('${temp.path}/history.sqlite'); store=OpenCodeSqlite(db);
    expect(store.message('msg_reopen')?['content'],[{'type':'text','text':'durable'}]);
    final result=store.publishAll([event('test.counted',{})]);
    expect(result.single['durable']['seq'],3);
  });
}
