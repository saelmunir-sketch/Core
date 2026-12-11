-- PostgreSQL upgrade for the Abyan dispatch department. The application owns the
-- district groups, fences and membership; resolve these on each new dispatch.
DO $upgrade$
BEGIN
 IF to_regnamespace('abyan_dispatch') IS NULL AND to_regclass('abyan_preview.routing') IS NOT NULL THEN
   ALTER SCHEMA abyan_preview RENAME TO abyan_dispatch;
 END IF;
END $upgrade$;
CREATE SCHEMA IF NOT EXISTS abyan_dispatch;

CREATE TABLE IF NOT EXISTS abyan_dispatch.routing (
 call_id integer PRIMARY KEY REFERENCES calls(callid) ON DELETE CASCADE,
 group_id integer,
 generated_dispatch_id integer,
 message_id integer,
 notified boolean NOT NULL DEFAULT false
);

CREATE OR REPLACE FUNCTION abyan_dispatch.fence_contains(fence text, pin point) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE outline polygon;
BEGIN
 SELECT ('(' || string_agg(format('(%s,%s)', (v->>'lng')::numeric, (v->>'lat')::numeric), ',' ORDER BY n) || ')')::polygon
 INTO outline FROM jsonb_array_elements(fence::jsonb) WITH ORDINALITY p(v,n)
 HAVING count(*) >= 3 AND bool_and(coalesce(
   (v->>'lat')::numeric BETWEEN -90 AND 90 AND (v->>'lng')::numeric BETWEEN -180 AND 180, false));
 RETURN pin <@ outline;
EXCEPTION WHEN data_exception THEN RETURN false;
END $$;

CREATE OR REPLACE FUNCTION abyan_dispatch.district_at(dept integer, coords text) RETURNS integer
LANGUAGE plpgsql STABLE STRICT AS $$
DECLARE parts text[]; pin point; matches integer[];
BEGIN
 parts := regexp_match(coords, '^\s*([+-]?[0-9]+(?:\.[0-9]+)?)\s*,\s*([+-]?[0-9]+(?:\.[0-9]+)?)\s*$');
 IF parts IS NULL OR abs(parts[1]::numeric)>90 OR abs(parts[2]::numeric)>180 THEN RETURN NULL; END IF;
 pin := point(parts[2]::float8, parts[1]::float8);
 SELECT array_agg(g.departmentgroupid) INTO matches FROM departmentgroups g
 WHERE g.departmentid=dept AND g.type=1 AND g.name LIKE 'مديرية %'
 AND abyan_dispatch.fence_contains(g.geofence::text,pin);
 IF cardinality(matches)=1 THEN RETURN matches[1]; END IF;
 RETURN NULL;
END $$;

-- A station member's dispatch scope looks down the hierarchy, so an explicit
-- personal assignment lets that member open the district call from their inbox.
CREATE TABLE IF NOT EXISTS abyan_dispatch.station_assignments (
 dispatch_id integer PRIMARY KEY REFERENCES calldispatches(calldispatchid) ON DELETE CASCADE
);
CREATE OR REPLACE FUNCTION abyan_dispatch.include_station_members(cid integer, district integer, members text[])
RETURNS void LANGUAGE sql AS $$
 WITH inserted AS (
   INSERT INTO calldispatches(callid,userid)
    SELECT cid,person FROM unnest(members) AS recipients(person)
    WHERE NOT EXISTS (SELECT FROM departmentgroupmembers gm WHERE gm.departmentgroupid=district AND gm.userid=person)
      AND NOT EXISTS (SELECT FROM calldispatches d WHERE d.callid=cid AND d.userid=person)
   RETURNING calldispatchid
 ) INSERT INTO abyan_dispatch.station_assignments SELECT calldispatchid FROM inserted;
$$;
CREATE OR REPLACE FUNCTION abyan_dispatch.keep_manual_recipient() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 IF EXISTS (SELECT FROM abyan_dispatch.routing WHERE call_id=NEW.callid) THEN
   DELETE FROM calldispatches d USING abyan_dispatch.station_assignments a
    WHERE a.dispatch_id=d.calldispatchid AND d.callid=NEW.callid AND d.userid=NEW.userid
      AND d.calldispatchid<>NEW.calldispatchid;
 END IF;
 RETURN NULL;
END $$;
CREATE OR REPLACE TRIGGER abyan_manual_recipient AFTER INSERT ON calldispatches
 FOR EACH ROW EXECUTE FUNCTION abyan_dispatch.keep_manual_recipient();

CREATE OR REPLACE FUNCTION abyan_dispatch.route_call() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE r abyan_dispatch.routing; target integer; district_name text; ids text[]; msg integer; provisional integer;
BEGIN
 IF TG_OP='INSERT' THEN
   IF NEW.isdeleted OR NEW.state NOT IN (0,8) OR NOT EXISTS (
     SELECT FROM departments d WHERE d.departmentid=NEW.departmentid
       AND translate(d.name::text,'أإآ','ااا') ~ '(^|[^[:alnum:]])ابين($|[^[:alnum:]])'
   ) THEN RETURN NULL; END IF;
   INSERT INTO abyan_dispatch.routing(call_id) VALUES(NEW.callid) ON CONFLICT DO NOTHING;
 END IF;
 SELECT * INTO r FROM abyan_dispatch.routing WHERE call_id=NEW.callid FOR UPDATE;
 IF NOT FOUND OR r.notified OR NEW.isdeleted OR NEW.state NOT IN (0,8) THEN RETURN NULL; END IF;
 target := abyan_dispatch.district_at(NEW.departmentid, NEW.geolocationdata::text);
 IF target IS DISTINCT FROM r.group_id THEN
   IF r.generated_dispatch_id IS NOT NULL THEN
     DELETE FROM calldispatchgroups WHERE calldispatchgroupid=r.generated_dispatch_id AND callid=NEW.callid;
   END IF;
   IF target IS NOT NULL AND NOT EXISTS (
     SELECT FROM calldispatchgroups WHERE callid=NEW.callid AND departmentgroupid=target
   ) THEN
     INSERT INTO calldispatchgroups(callid,departmentgroupid,dispatchcount,dispatchedon)
     VALUES(NEW.callid,target,0,timezone('UTC',now())) RETURNING calldispatchgroupid INTO provisional;
   END IF;
   UPDATE abyan_dispatch.routing SET group_id=target, generated_dispatch_id=provisional WHERE call_id=NEW.callid;
 END IF;
 IF target IS NULL OR NEW.state<>0 OR NEW.dispatchclaimedon IS NOT NULL OR
    (NEW.dispatchon IS NOT NULL AND NOT coalesce(NEW.hasbeendispatched,false)) THEN RETURN NULL; END IF;

 -- Notify active members, including personnel assigned to a station beneath the district.
 WITH RECURSIVE tree(id) AS (
   SELECT target UNION SELECT g.departmentgroupid FROM departmentgroups g JOIN tree t ON t.id=g.parentdepartmentgroupid WHERE g.departmentid=NEW.departmentid
 )
 SELECT array_agg(DISTINCT m.userid::text) INTO ids FROM tree t JOIN departmentgroupmembers gm ON gm.departmentgroupid=t.id
 JOIN departmentmembers m ON m.userid=gm.userid AND m.departmentid=NEW.departmentid
 WHERE m.isactive AND NOT coalesce(m.isdisabled,false) AND NOT m.isdeleted;
 IF cardinality(ids)>0 THEN
   PERFORM abyan_dispatch.include_station_members(NEW.callid,target,ids);
   SELECT name INTO district_name FROM departmentgroups WHERE departmentgroupid=target;
   INSERT INTO messages(departmentid,subject,body,senton,isbroadcast,systemgenerated,type)
   VALUES(NEW.departmentid,format('بلاغ جديد مسند إلى %s (رقم %s)',district_name,NEW.callid),
     format('أُسند البلاغ إلى مديريتكم بناءً على موقعه. <a href="/User/Dispatch/ViewCall?callId=%s">فتح البلاغ ومباشرته</a>',NEW.callid),
     timezone('UTC',now()),false,true,0) RETURNING messageid INTO msg;
   INSERT INTO messagerecipients(departmentid,messageid,userid,isdeleted)
     SELECT NEW.departmentid,msg,u,false FROM unnest(ids) u;
   UPDATE abyan_dispatch.routing SET notified=true,message_id=msg WHERE call_id=NEW.callid;
 END IF;
 RETURN NULL;
END $$;

-- A caller can explicitly select the same district while saving the new call. Keep the
-- application's row (including its dispatch history) and remove only our provisional row.
CREATE OR REPLACE FUNCTION abyan_dispatch.keep_manual_dispatch() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE prior integer;
BEGIN
 SELECT generated_dispatch_id INTO prior FROM abyan_dispatch.routing
 WHERE call_id=NEW.callid AND group_id=NEW.departmentgroupid FOR UPDATE;
 IF prior IS NOT NULL AND prior<>NEW.calldispatchgroupid THEN
   DELETE FROM calldispatchgroups WHERE calldispatchgroupid=prior AND callid=NEW.callid;
   UPDATE abyan_dispatch.routing SET generated_dispatch_id=NULL WHERE call_id=NEW.callid;
 END IF;
 RETURN NULL;
END $$;
CREATE OR REPLACE TRIGGER abyan_manual_dispatch AFTER INSERT ON calldispatchgroups
 FOR EACH ROW EXECUTE FUNCTION abyan_dispatch.keep_manual_dispatch();
CREATE OR REPLACE TRIGGER abyan_new_call AFTER INSERT ON calls
 FOR EACH ROW EXECUTE FUNCTION abyan_dispatch.route_call();
CREATE OR REPLACE TRIGGER abyan_dispatch_transition AFTER UPDATE OF state,geolocationdata,dispatchon,hasbeendispatched,dispatchclaimedon ON calls
 FOR EACH ROW WHEN (
  (OLD.state,OLD.geolocationdata,OLD.dispatchon,OLD.hasbeendispatched,OLD.dispatchclaimedon)
  IS DISTINCT FROM (NEW.state,NEW.geolocationdata,NEW.dispatchon,NEW.hasbeendispatched,NEW.dispatchclaimedon))
 EXECUTE FUNCTION abyan_dispatch.route_call();

-- The old preview-only lookup used a fixed list of group IDs and department 3.
DROP FUNCTION IF EXISTS abyan_dispatch.district_at(text);
