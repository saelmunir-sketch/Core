BEGIN;
DO $test$
DECLARE cid integer; mid int; g int; u text; ids int[]; other_id int;
BEGIN
 INSERT INTO calls(departmentid,reportinguserid,name,natureofcall,loggedon,state,geolocationdata)
 SELECT 3,reportinguserid,'اختبار مؤقت','اختبار',timezone('UTC',now()),8,'13.928,46.083' FROM calls WHERE callid=4 RETURNING callid INTO cid;
 SELECT group_id,message_id INTO g,mid FROM abyan_preview.routing WHERE call_id=cid;
 IF g IS DISTINCT FROM abyan_preview.district_at('13.928,46.083') OR mid IS NOT NULL THEN RAISE EXCEPTION 'pending assignment'; END IF;
 UPDATE calls SET geolocationdata='13.223,45.306',state=0,dispatchon=timezone('UTC',now())+interval '1 day',hasbeendispatched=false WHERE callid=cid;
 SELECT group_id,message_id INTO g,mid FROM abyan_preview.routing WHERE call_id=cid;
 IF g IS DISTINCT FROM abyan_preview.district_at('13.223,45.306') OR mid IS NOT NULL OR (SELECT count(*) FROM calldispatchgroups WHERE callid=cid)<>1 THEN RAISE EXCEPTION 'scheduled relocation'; END IF;
 INSERT INTO calldispatchgroups(callid,departmentgroupid,dispatchcount) VALUES(cid,g,0);
 UPDATE calls SET hasbeendispatched=true, dispatchclaimedon=timezone('UTC',now()) WHERE callid=cid;
 IF EXISTS(SELECT FROM abyan_preview.routing WHERE call_id=cid AND notified) THEN RAISE EXCEPTION 'premature delivery'; END IF;
 UPDATE calls SET dispatchclaimedon=NULL WHERE callid=cid;
 SELECT message_id INTO mid FROM abyan_preview.routing WHERE call_id=cid;
 IF mid IS NULL OR (SELECT count(*) FROM messagerecipients WHERE messageid=mid)<>2 THEN RAISE EXCEPTION 'recipient fanout'; END IF;
 SELECT id INTO u FROM aspnetusers WHERE username='qa-base-rowan.ellis-abyan';
 IF (SELECT count(*) FROM calldispatches WHERE callid=cid AND userid=u)<>1 THEN RAISE EXCEPTION 'station member access'; END IF;
 INSERT INTO calldispatches(callid,userid) VALUES(cid,u);
 UPDATE calls SET geolocationdata='13.224,45.307' WHERE callid=cid;
 IF (SELECT count(*) FROM calldispatchgroups WHERE callid=cid)<>1 OR (SELECT count(*) FROM calldispatches WHERE callid=cid AND userid=u)<>1 OR (SELECT count(*) FROM messages WHERE subject LIKE '%(رقم '||cid||')')<>1 THEN RAISE EXCEPTION 'duplicate'; END IF;
 IF EXISTS(SELECT FROM messagerecipients mr JOIN departmentmembers m ON mr.userid=m.userid AND m.departmentid=3 WHERE mr.messageid=mid AND m.isdisabled) THEN RAISE EXCEPTION 'disabled recipient'; END IF;
 INSERT INTO calls(departmentid,reportinguserid,name,natureofcall,loggedon,state,geolocationdata)
 SELECT 3,reportinguserid,'اختبار مؤقت','اختبار',timezone('UTC',now()),0,'0,0' FROM calls WHERE callid=4 RETURNING callid INTO other_id;
 IF EXISTS(SELECT FROM abyan_preview.routing WHERE call_id=other_id AND (notified OR group_id IS NOT NULL)) THEN RAISE EXCEPTION 'outside district'; END IF;
 RAISE NOTICE 'PASS pending/scheduled timing, re-location, one group/message, station access, disabled user exclusion and outside coverage';
END $test$;
ROLLBACK;
