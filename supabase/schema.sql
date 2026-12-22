-- Ejecutar completo, una sola vez, en Supabase > SQL Editor
create table funcionarios(cedula text primary key, nombre text not null, fecha_expedicion date not null, area text, activo boolean not null default true);
create table tipos_permiso(id serial primary key, categoria text not null, nombre text not null unique, dias_min int not null default 5 check(dias_min>=0), requiere_soporte boolean not null default false, activo boolean not null default true);
create table festivos(fecha date primary key);
create table dias_deshabilitados(fecha date primary key, motivo text not null, creado_por uuid default auth.uid(), creado_en timestamptz default now());
create table solicitudes(id uuid primary key default gen_random_uuid(), cedula text not null references funcionarios, tipo_id int not null references tipos_permiso,
  desde date not null, hasta date not null check(hasta>=desde), estado text not null default 'Pendiente' check(estado in('Pendiente','Aprobado','Negado','Cancelado')),
  acepta_aviso boolean not null check(acepta_aviso), autoriza_datos boolean not null, creado_en timestamptz default now());
create table adjuntos(id uuid primary key default gen_random_uuid(), solicitud_id uuid not null references solicitudes on delete cascade, drive_id text not null, nombre text, mime text, bytes int);
create table admins(user_id uuid primary key references auth.users);
create table intentos(cedula text, en timestamptz default now());
create table bitacora(id bigserial primary key, accion text, detalle jsonb, actor text, en timestamptz default now());

create function es_admin() returns boolean language sql stable security definer set search_path=public as
$$ select exists(select 1 from admins where user_id=auth.uid()) $$;

do $$ declare t text; begin
  foreach t in array array['funcionarios','tipos_permiso','festivos','dias_deshabilitados','solicitudes','adjuntos','admins','intentos','bitacora'] loop
    execute format('alter table %I enable row level security',t);
  end loop;
  foreach t in array array['funcionarios','tipos_permiso','festivos','dias_deshabilitados','solicitudes','adjuntos'] loop
    execute format('create policy admin_todo on %I for all to authenticated using(es_admin()) with check(es_admin())',t);
  end loop;
end $$;
create policy admin_lee on bitacora for select to authenticated using(es_admin());

-- Máximo 5 intentos fallidos por cédula cada 15 minutos
create function validar(c text, f date) returns boolean language plpgsql security definer set search_path=public as $$
begin
  if (select count(*) from intentos where cedula=c and en>now()-interval '15 min')>=5 then return false; end if;
  if exists(select 1 from funcionarios where cedula=c and fecha_expedicion=f and activo) then return true; end if;
  insert into intentos(cedula) values(c); return false;
end $$;

-- El día de la solicitud es el día 1; hábiles de lunes a sábado sin festivos
create function primera_fecha(dias int) returns date language plpgsql stable security definer set search_path=public as $$
declare d date := (now() at time zone 'America/Bogota')::date; n int := 0;
begin
  if dias=0 then return d; end if;
  loop
    if extract(dow from d)<>0 and not exists(select 1 from festivos where fecha=d) then n:=n+1; end if;
    exit when n>=dias; d:=d+1;
  end loop;
  d:=d+1;
  while extract(dow from d)=0 or exists(select 1 from festivos where fecha=d) loop d:=d+1; end loop;
  return d;
end $$;

create function ingresar(c text, f date) returns jsonb language plpgsql security definer set search_path=public as $$
begin
  if not validar(c,f) then return null; end if;
  return jsonb_build_object(
    'nombre',(select nombre from funcionarios where cedula=c),
    'tipos',(select coalesce(jsonb_agg(to_jsonb(t) order by categoria,nombre),'[]') from tipos_permiso t where activo),
    'solicitudes',(select coalesce(jsonb_agg(jsonb_build_object('id',s.id,'tipo',t.nombre,'desde',desde,'hasta',hasta,'estado',estado) order by s.creado_en desc),'[]')
                   from solicitudes s join tipos_permiso t on t.id=s.tipo_id where s.cedula=c));
end $$;

create function calendario(c text, f date, tipo int) returns jsonb language plpgsql security definer set search_path=public as $$
begin
  if not validar(c,f) then return null; end if;
  return jsonb_build_object(
    'primera',primera_fecha((select dias_min from tipos_permiso where id=tipo)),
    'festivos',(select coalesce(jsonb_agg(fecha),'[]') from festivos),
    'no',(select coalesce(jsonb_agg(fecha),'[]') from dias_deshabilitados),
    'ocupados',(select coalesce(jsonb_agg(distinct g::date),'[]') from solicitudes s, generate_series(s.desde,s.hasta,interval '1 day') g where s.estado in('Pendiente','Aprobado')));
end $$;

create function crear_solicitud(c text, f date, tipo int, d date, h date, aviso boolean, datos boolean) returns uuid language plpgsql security definer set search_path=public as $$
declare nuevo uuid; minimo int;
begin
  if not validar(c,f) then raise exception 'Datos no válidos'; end if;
  select dias_min into minimo from tipos_permiso where id=tipo and activo;
  if minimo is null or d is null or h is null or d<primera_fecha(minimo) or h<d or h-d>60 then raise exception 'Fechas o tipo no válidos'; end if;
  if aviso is not true then raise exception 'Debe aceptar el aviso'; end if;
  if exists(select 1 from dias_deshabilitados where fecha between d and h) then raise exception 'El rango incluye días no disponibles'; end if;
  insert into solicitudes(cedula,tipo_id,desde,hasta,acepta_aviso,autoriza_datos) values(c,tipo,d,h,true,coalesce(datos,false)) returning id into nuevo;
  return nuevo;
end $$;

create function cancelar(c text, f date, sid uuid) returns boolean language plpgsql security definer set search_path=public as $$
begin
  if not validar(c,f) then return false; end if;
  update solicitudes set estado='Cancelado' where id=sid and cedula=c and estado='Pendiente';
  return found;
end $$;

create function al_deshabilitar() returns trigger language plpgsql security definer set search_path=public as $$
begin
  update solicitudes set estado='Negado' where new.fecha between desde and hasta and estado in('Pendiente','Aprobado');
  insert into bitacora(accion,detalle,actor) values('deshabilitar',to_jsonb(new),coalesce(auth.uid()::text,'sistema'));
  return new;
end $$;
create trigger t_deshabilitar after insert on dias_deshabilitados for each row execute function al_deshabilitar();

create function al_cambiar_estado() returns trigger language plpgsql security definer set search_path=public as $$
begin
  insert into bitacora(accion,detalle,actor) values(new.estado,jsonb_build_object('solicitud',new.id,'antes',old.estado),coalesce(auth.uid()::text,'funcionario '||new.cedula));
  return new;
end $$;
create trigger t_estado after update of estado on solicitudes for each row when(old.estado is distinct from new.estado) execute function al_cambiar_estado();

revoke execute on function validar(text,date), primera_fecha(int) from public, anon, authenticated;

insert into tipos_permiso(categoria,nombre) values('Personal','Permiso personal'),('Personal','Diligencia personal'),('Salud','Cita médica');
insert into festivos values('2026-12-25'),('2027-01-01'),('2027-01-11'),('2027-03-22'),('2027-03-25'),('2027-03-26'),('2027-05-01'),('2027-05-10'),('2027-05-31'),('2027-06-07'),('2027-07-05'),('2027-07-12'),('2027-07-20'),('2027-08-07'),('2027-08-16'),('2027-10-18'),('2027-11-01'),('2027-11-15'),('2027-12-08'),('2027-12-25');

-- Administrador: créelo en Authentication > Users y luego ejecute:
-- insert into admins select id from auth.users where email='CORREO_DEL_ADMIN';
