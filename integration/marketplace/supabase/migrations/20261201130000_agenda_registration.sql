-- Contract approval is independent of the per-establishment Asaas activation.
CREATE OR REPLACE FUNCTION private.partner_onboarding_snapshot(p_partner_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare p public.partners%rowtype; r public.partner_registration_details%rowtype;
 t public.partner_terms_releases%rowtype; c public.partner_contract_deliveries%rowtype;
 s jsonb; steps jsonb; docs jsonb:='{}'; d jsonb; tid uuid; k text; ok boolean; accepted timestamptz;
begin
 select * into p from public.partners where id=p_partner_id;
 s:=private.partner_onboarding_snapshot_22w(p_partner_id);
 if p.approved_at is not null and not exists(select 1 from public.partner_registration_details where partner_id=p.id) then return s||'{"flow":"22w"}'::jsonb; end if;
 select * into r from public.partner_registration_details where partner_id=p.id;
 select coalesce(jsonb_agg(x),'[]') into steps from jsonb_array_elements(s->'steps') x where x->>'key' in ('address','spaces','photos','admin_review');
 ok:=not exists(select 1 from unnest(array[p.trade_name,p.legal_name,p.cnpj,p.responsible_name,p.email::text,p.phone]) x where nullif(trim(x),'') is null or x in ('A informar','A cadastrar'));
 steps:=jsonb_build_array(jsonb_build_object('key','profile','label','Empresa e responsável completos','done',ok))||steps;
 foreach k in array coalesce(r.requested_documents,'{}') loop
  select id into tid from public.partner_documents where partner_id=p.id and document_type=k order by created_at desc,id desc limit 1;
  d:=private.registration_document(p.id,tid,k,true);
  steps:=steps||jsonb_build_array(jsonb_build_object('key','document:'||k,'label',case when k='Contrato social' then 'Representação legal conferida (contrato social, CCMEI ou equivalente)' else k||' conferido' end,'done',d is not null));
 end loop;
 select * into t from public.partner_terms_releases where partner_id=p.id order by published_at desc,id desc limit 1;
 docs:=jsonb_build_object('terms',private.registration_document(p.id,t.terms_document_id,'Termos de uso',true),
  'privacy',private.registration_document(p.id,t.privacy_document_id,'Política de privacidade',true));
 ok:=t.id is not null and docs->>'terms' is not null and docs->>'privacy' is not null;
 select a.accepted_at into accepted from public.partner_terms_acceptances a join public.partner_applications pa on pa.id=p.application_id
  where a.release_id=t.id and a.profile_id=pa.requester_user_id;
 steps:=steps||jsonb_build_array(jsonb_build_object('key','acceptance','label','Termos aceitos e ciência da privacidade registrada','done',ok and accepted is not null));
 select * into c from public.partner_contract_deliveries where partner_id=p.id order by created_at desc,id desc limit 1;
 docs:=docs||jsonb_build_object('proposal',private.registration_document(p.id,c.proposal_document_id,'Contrato de parceria',true),
  'contract',private.registration_document(p.id,c.signed_document_id,'Contrato de parceria',false));
 steps:=steps||jsonb_build_array(jsonb_build_object('key','contract','label','Contrato assinado e validado pela Administração','done',coalesce(c.status='validated' and c.reviewed_by is not null
  and private.registration_document(p.id,c.signed_document_id,'Contrato de parceria',true) is not null and docs->>'proposal' is not null,false)));
 return s||jsonb_build_object('flow','22x','steps',steps,'ready',not exists(select 1 from jsonb_array_elements(steps) x where (x->>'done')::boolean is distinct from true),
  'legal_documents',docs,'legal_documents_ready',ok,'terms_release_id',t.id,'accepted_at',case when ok then accepted else null end,
  'contract_delivery',to_jsonb(c),'requested_documents',coalesce(r.requested_documents,'{}'),
  'bank',null,'bank_review',null,
  'bank_validated',null,'bank_required',false,'preserved_document_ids',(select coalesce(jsonb_agg(id),'[]') from public.partner_documents where partner_id=p.id and private.registration_document_preserved(id)));
end; $function$;

CREATE OR REPLACE FUNCTION public.partner_registration_action(p_partner_id uuid, p_action text, p_data jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare p public.partners%rowtype; r public.partner_registration_details%rowtype;
 t public.partner_terms_releases%rowtype; c public.partner_contract_deliveries%rowtype;
 d jsonb; bank jsonb; s jsonb; id1 uuid; id2 uuid; msg text; k text; val text; v_status text;
begin
 perform public.assert_partner_operation(p_partner_id,'manage_profile');
 if auth.uid() is null then raise exception 'UNAUTHORIZED'; end if;
 if p_data is null or jsonb_typeof(p_data)<>'object' then raise exception 'Dados inválidos'; end if;
 select * into p from public.partners where id=p_partner_id for update;
 if p.id is null or p.onboarding_version=0 or p.status<>'under_review' then raise exception 'Parceiro não está em validação'; end if;
 if p_action in ('publish_terms','propose_contract','review_contract','verify_bank','request_document') then
  if not private.is_admin() then raise exception 'ADMIN_REQUIRED'; end if;
 elsif p_action in ('accept_terms','return_contract','save_bank') then
  if private.is_partner_applicant(p.id) is distinct from true then raise exception 'Apenas o responsável pode executar esta ação'; end if;
 else raise exception 'Ação inválida'; end if;
 insert into public.partner_registration_details(partner_id) values(p.id) on conflict do nothing;
 select * into r from public.partner_registration_details where partner_id=p.id for update;
 if p_action in ('save_bank','verify_bank') then
  raise exception 'A habilitação financeira é feita separadamente no Financeiro.';
 elsif p_action='publish_terms' then
  id1:=(p_data->>'terms_id')::uuid; id2:=(p_data->>'privacy_id')::uuid;
  if private.registration_document(p.id,id1,'Termos de uso') is null or private.registration_document(p.id,id2,'Política de privacidade') is null or exists(select 1 from public.partner_documents where id in(id1,id2) and mime_type is distinct from 'application/pdf') then raise exception 'Envie os dois documentos oficiais'; end if;
  if exists(select 1 from public.partner_documents d where d.id in(id1,id2) and not exists(select 1 from public.platform_admins where profile_id=d.uploaded_by)) then raise exception 'A Administração deve fornecer os documentos'; end if;
  if exists(select 1 from public.partner_terms_releases where partner_id=p.id and terms_document_id=id1 and privacy_document_id=id2) then return private.partner_onboarding_snapshot(p.id); end if;
  perform public.admin_review_partner_document(id1,'Validado','Documento oficial disponibilizado pela Administração');
  perform public.admin_review_partner_document(id2,'Validado','Documento oficial disponibilizado pela Administração');
  insert into public.partner_terms_releases(partner_id,terms_document_id,privacy_document_id,published_by) values(p.id,id1,id2,auth.uid());
  update public.partners set terms_status='Pendente',privacy_status='Pendente' where id=p.id;
  perform private.notify_registration(p.id,false,'Termos e privacidade disponíveis','Abra os dois documentos e registre seu aceite no Portal do parceiro.');
 elsif p_action='accept_terms' then
  if (p_data->>'confirmed') is distinct from 'true' then raise exception 'Confirme o aceite dos termos e a ciência da privacidade'; end if;
  s:=private.partner_onboarding_snapshot(p.id);
  if (s->>'legal_documents_ready')::boolean is distinct from true then raise exception 'Aguarde a disponibilização dos termos e da privacidade'; end if;
  if p_data->>'release_id' is distinct from s->>'terms_release_id' then raise exception 'Os documentos mudaram. Leia as versões atuais'; end if;
  if s->>'accepted_at' is not null then return s; end if;
  insert into public.partner_terms_acceptances(partner_id,release_id,profile_id,declaration)
   values(p.id,(s->>'terms_release_id')::uuid,auth.uid(),'Aceito os Termos de Uso e declaro ciência da Política de Privacidade.');
  update public.partners set terms_status='Aceitos',privacy_status='Aceita' where id=p.id;
  perform private.notify_registration(p.id,true,'Aceites do parceiro registrados','O responsável aceitou os termos e declarou ciência da privacidade.');
 elsif p_action='propose_contract' then
  id1:=(p_data->>'document_id')::uuid;
  if private.registration_document(p.id,id1,'Contrato de parceria') is null or not exists(select 1 from public.partner_documents where id=id1 and mime_type='application/pdf') or not exists(select 1 from public.partner_documents d join public.platform_admins a on a.profile_id=d.uploaded_by where d.id=id1) then raise exception 'A Administração deve disponibilizar o contrato'; end if;
  if exists(select 1 from public.partner_contract_deliveries where proposal_document_id=id1) then return private.partner_onboarding_snapshot(p.id); end if;
  perform public.admin_review_partner_document(id1,'Validado','Versão disponibilizada para assinatura; não comprova assinatura');
  insert into public.partner_contract_deliveries(partner_id,proposal_document_id,created_by) values(p.id,id1,auth.uid());
  update public.partners set contract_status='Enviado' where id=p.id;
  perform private.notify_registration(p.id,false,'Contrato disponível para assinatura','Baixe o contrato, assine e devolva o arquivo pelo Portal do parceiro.');
 elsif p_action='return_contract' then
  select * into c from public.partner_contract_deliveries where partner_id=p.id order by created_at desc,id desc limit 1 for update;
  if c.id is null or c.id::text is distinct from p_data->>'delivery_id' then raise exception 'O contrato mudou. Abra a versão atual'; end if;
  if c.status not in ('proposed','rejected') then raise exception 'O contrato já foi enviado. Aguarde a conferência'; end if;
  id1:=(p_data->>'document_id')::uuid;
  if private.registration_document(p.id,id1,'Contrato de parceria') is null or not exists(select 1 from public.partner_documents where id=id1 and uploaded_by=auth.uid())
   or id1=c.proposal_document_id then raise exception 'Envie o arquivo assinado pela conta responsável'; end if;
  val:=p_data->>'method';
  if val is null or val not in ('handwritten','govbr','icp_brasil') then raise exception 'Informe a modalidade de assinatura'; end if;
  if val<>'handwritten' and not exists(select 1 from public.partner_documents where id=id1 and mime_type='application/pdf') then raise exception 'Envie o PDF original com a assinatura eletrônica'; end if;
  -- Reenvio conserva a tentativa anterior em vez de sobrescrever seu arquivo.
  if c.signed_document_id is not null then raise exception 'Solicite à Administração uma nova disponibilização do contrato'; end if;
  update public.partner_contract_deliveries set signed_document_id=id1,signature_method=val,submitted_by=auth.uid(),submitted_at=clock_timestamp(),status='submitted' where id=c.id;
  update public.partners set contract_status='Em análise' where id=p.id;
  perform private.notify_registration(p.id,true,'Contrato assinado recebido','Confira o arquivo devolvido, os poderes do representante e as assinaturas.');
 elsif p_action='review_contract' then
  select * into c from public.partner_contract_deliveries where partner_id=p.id order by created_at desc,id desc limit 1 for update;
  if c.id is null or c.status<>'submitted' or c.id::text is distinct from p_data->>'delivery_id' or c.signed_document_id::text is distinct from p_data->>'document_id' then raise exception 'Reabra o contrato enviado para conferência'; end if;
  msg:=trim(coalesce(p_data->>'notes','')); v_status:=p_data->>'status';
  if msg='' or v_status is null or v_status not in ('validated','rejected') then raise exception 'Informe a decisão e o parecer'; end if;
  if v_status='validated' then
   if (p_data->>'signatures_confirmed') is distinct from 'true' then raise exception 'Confirme as assinaturas das partes e os poderes de representação'; end if;
   if c.signature_method<>'handwritten' and (p_data->>'digital_verified') is distinct from 'true' then raise exception 'Confira o PDF original no VALIDAR e registre o resultado no parecer'; end if;
   if private.registration_document(p.id,c.signed_document_id,'Contrato de parceria') is null then raise exception 'Arquivo assinado não encontrado'; end if;
  end if;
  perform public.admin_review_partner_document(c.signed_document_id,case when v_status='validated' then 'Validado' else 'Rejeitado' end,msg);
  update public.partner_contract_deliveries set status=v_status,reviewed_by=auth.uid(),reviewed_at=clock_timestamp(),review_notes=msg where id=c.id;
  update public.partners set contract_status=case when v_status='validated' then 'Assinado' else 'Rejeitado' end where id=p.id;
  perform private.notify_registration(p.id,false,'Conferência do contrato',msg);
 elsif p_action='request_document' then
  val:=p_data->>'type'; msg:=trim(coalesce(p_data->>'notes',''));
  if val is null or val not in ('Cartão CNPJ','Contrato social','Comprovante de endereço','Licença ou alvará','Outro documento') or msg='' then raise exception 'Informe o documento complementar e a justificativa'; end if;
  if not val=any(r.requested_documents) then
   update public.partner_registration_details set requested_documents=array_append(requested_documents,val),updated_at=clock_timestamp() where partner_id=p.id;
  end if;
  perform private.notify_registration(p.id,false,'Documento complementar solicitado',val||': '||msg);
 end if;
 return private.partner_onboarding_snapshot(p.id);
end; $function$;
