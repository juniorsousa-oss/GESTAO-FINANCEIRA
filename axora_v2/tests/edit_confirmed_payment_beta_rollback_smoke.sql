-- Executar SOMENTE no projeto Supabase AXORA BETA. Todos os cadastros
-- ficticios e alteracoes sao revertidos ao final pela transacao externa.
BEGIN;
DO $smoke$
<<smoke_block>>
DECLARE
  uid bigint; wid uuid; fid bigint; holder bigint; a1 bigint; a2 bigint;
  rule_id bigint; occurrence_id bigint; movement_id bigint;
  request_id uuid:=gen_random_uuid(); out_json jsonb; expected jsonb; uid2 bigint;
BEGIN
  INSERT INTO axora_beta.finance_users(display_name,password_hash,is_admin,is_active)
  VALUES('AXORA EDICAO TESTE DESCARTAVEL','sem-login-teste',false,true)
  RETURNING id INTO uid;
  INSERT INTO axora_beta.finance_workspaces(name,created_by)
  VALUES('AXORA workspace descarte de teste',uid)
  RETURNING id INTO wid;
  INSERT INTO axora_beta.finance_workspace_members(workspace_id,user_id,role)
  VALUES(wid,uid,'owner');
  INSERT INTO axora_beta.finance_family_profiles(
    workspace_id,display_name,relationship,linked_user_id)
  VALUES(wid,'Pessoa de teste','principal',uid)
  RETURNING id INTO fid;
  INSERT INTO axora_beta.finance_bank_account_types(workspace_id,code,label)
  VALUES(wid,'corrente','Conta corrente');
  INSERT INTO axora_beta.finance_bank_holders(
    workspace_id,name,relationship,linked_user_id,family_profile_id)
  VALUES(wid,'Titular de teste','proprio',uid,fid)
  RETURNING id INTO holder;
  INSERT INTO axora_beta.finance_bank_accounts(
    workspace_id,holder_id,bank_name,nickname,manual_balance)
  VALUES(wid,holder,'Banco ficticio','Conta ficticia A',60)
  RETURNING id INTO a1;
  INSERT INTO axora_beta.finance_bank_accounts(
    workspace_id,holder_id,bank_name,nickname,manual_balance)
  VALUES(wid,holder,'Banco ficticio','Conta ficticia B',120)
  RETURNING id INTO a2;

  -- 1. Quitacao criada pelo app, com debito real em duas contas manuais.
  INSERT INTO axora_beta.finance_provision_rules(
    workspace_id,description,category,responsible,start_due_date,
    planned_value,value_mode,recurrence,frequency)
  VALUES(wid,'Exemplo pago','Outros','Pessoa de teste',current_date,
    91.05,'fixed','once','monthly')
  RETURNING id INTO rule_id;
  INSERT INTO axora_beta.finance_provision_occurrences(
    rule_id,workspace_id,sequence_no,due_date,planned_value,
    status,payment_date,paid_value)
  VALUES(rule_id,wid,1,current_date,91.05,'paid',current_date,91.05)
  RETURNING id INTO occurrence_id;
  INSERT INTO axora_beta.finance_movements(
    workspace_id,provision_occurrence_id,movement_date,description,value,
    category,competence,classification,allocation_value,fixed_variable)
  VALUES(wid,occurrence_id,current_date,'Pagamento ficticio',91.05,
    'Outros',to_char(current_date,'MM/YYYY'),'SAÍDA',0,'FIXO')
  RETURNING id INTO movement_id;
  INSERT INTO axora_beta.finance_family_balance_debits(
    workspace_id,request_id,movement_id,actor_user_id,amount)
  VALUES(wid,request_id,movement_id,uid,91.05);
  INSERT INTO axora_beta.finance_family_balance_debit_sources(
    workspace_id,request_id,movement_id,payer_profile_id,account_id,amount)
  VALUES(wid,request_id,movement_id,fid,a1,40),
        (wid,request_id,movement_id,fid,a2,51.05);


  INSERT INTO axora_beta.finance_family_payment_allocations(workspace_id,movement_id,payer_profile_id,amount)
    VALUES(wid,movement_id,fid,91.05);
  INSERT INTO axora_beta.finance_family_cost_allocations(workspace_id,movement_id,profile_id,amount)
    VALUES(wid,movement_id,fid,91.05);
  expected:=jsonb_build_object('description','Pagamento ficticio','category','Outros','movement_date',current_date,'value','91.05');
  out_json:=axora_beta.axora_family_edit_paid_record(wid,uid,movement_id,occurrence_id,expected,
    'Pagamento corrigido','Teste',current_date-1,100.00);
  IF (out_json->>'wallet_delta')::numeric<>-8.95
    OR (SELECT sum(manual_balance) FROM axora_beta.finance_bank_accounts WHERE id IN (a1,a2))<>171.05
    OR (SELECT sum(s.amount) FROM axora_beta.finance_family_balance_debit_sources s WHERE s.movement_id=smoke_block.movement_id)<>100
    OR (SELECT sum(c.amount) FROM axora_beta.finance_family_cost_allocations c WHERE c.movement_id=smoke_block.movement_id)<>100
    OR (SELECT sum(p.amount) FROM axora_beta.finance_family_payment_allocations p WHERE p.movement_id=smoke_block.movement_id)<>100
    OR (SELECT paid_value FROM axora_beta.finance_provision_occurrences WHERE id=occurrence_id AND status='paid') IS DISTINCT FROM 100::numeric
    OR (SELECT payment_date FROM axora_beta.finance_provision_occurrences WHERE id=occurrence_id) IS DISTINCT FROM current_date-1
  THEN RAISE EXCEPTION 'Aumento não refletiu nos vínculos e saldos'; END IF;
  BEGIN
    PERFORM axora_beta.axora_family_edit_paid_record(wid,uid,movement_id,occurrence_id,expected,'Teste','Outros',current_date,90);
    RAISE EXCEPTION 'EDIÇÃO_DESATUALIZADA_ACEITA';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'O registro mudou%' THEN RAISE; END IF;
  END;
  expected:=jsonb_build_object('description','Pagamento corrigido','category','Teste','movement_date',current_date-1,'value',100);
  BEGIN
    PERFORM axora_beta.axora_family_edit_paid_record(wid,uid,movement_id,occurrence_id,expected,'Teste','Outros',current_date,900);
    RAISE EXCEPTION 'SALDO_INSUFICIENTE_ACEITO';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Saldo insuficiente%' THEN RAISE; END IF;
  END;
  IF (SELECT sum(manual_balance) FROM axora_beta.finance_bank_accounts WHERE id IN (a1,a2))<>171.05
    THEN RAISE EXCEPTION 'A falha não reverteu saldos'; END IF;
  out_json:=axora_beta.axora_family_edit_paid_record(wid,uid,movement_id,occurrence_id,expected,
    'Pagamento a menor','Teste',current_date-1,88.80);
  IF (out_json->>'wallet_delta')::numeric<>11.20
    OR (SELECT sum(manual_balance) FROM axora_beta.finance_bank_accounts WHERE id IN (a1,a2))<>182.25
    OR (SELECT count(*) FROM axora_beta.finance_movements m WHERE m.provision_occurrence_id=smoke_block.occurrence_id)<>1
    OR (SELECT count(*) FROM axora_beta.finance_paid_record_edits e WHERE e.movement_id=smoke_block.movement_id)<>2
  THEN RAISE EXCEPTION 'Redução, vínculo ou auditoria incorreta'; END IF;

  expected:=jsonb_build_object('description','Pagamento a menor','category','Teste','movement_date',current_date-1,'value','88.80');
  out_json:=axora_beta.axora_family_edit_paid_record(wid,uid,movement_id,occurrence_id,expected,
    'Pagamento alterado','Teste',current_date-1,90,jsonb_build_object(
      'expected',axora_beta.axora_paid_record_details(wid,movement_id),
      'label','casal',
      'costs',jsonb_build_array(jsonb_build_object('profile_id',fid,'amount',90)),
      'payments',jsonb_build_array(jsonb_build_object('profile_id',fid,'amount',90)),
      'sources',jsonb_build_array(jsonb_build_object('profile_id',fid,'account_id',a1,'amount',90))));
  IF (out_json->>'wallet_delta')::numeric<>-1.20
    OR (SELECT manual_balance FROM axora_beta.finance_bank_accounts WHERE id=a1)<>10
    OR (SELECT manual_balance FROM axora_beta.finance_bank_accounts WHERE id=a2)<>171.05
    OR (axora_beta.axora_paid_record_details(wid,movement_id)->>'label')<>'casal'
    OR (SELECT count(*) FROM axora_beta.finance_family_balance_debit_sources x WHERE x.movement_id=smoke_block.movement_id)<>1
  THEN RAISE EXCEPTION 'Troca de conta e de visibilidade incorreta'; END IF;
  expected:=jsonb_build_object('description','Pagamento alterado','category','Teste','movement_date',current_date-1,'value',90);
  out_json:=axora_beta.axora_family_edit_paid_record(wid,uid,movement_id,occurrence_id,expected,
    'Pagamento alterado','Teste',current_date-1,90,jsonb_build_object(
      'expected',axora_beta.axora_paid_record_details(wid,movement_id),
      'costs',jsonb_build_array(jsonb_build_object('profile_id',fid,'amount',90)),
      'payments',jsonb_build_array(jsonb_build_object('profile_id',fid,'amount',90))));
  IF (out_json->>'wallet_delta')::numeric<>90
    OR (SELECT manual_balance FROM axora_beta.finance_bank_accounts WHERE id=a1)<>100
    OR (axora_beta.axora_paid_record_details(wid,movement_id)->>'balance_mode')<>'none'
    OR (SELECT paid_value FROM axora_beta.finance_provision_occurrences WHERE id=occurrence_id AND status='paid') IS DISTINCT FROM 90::numeric
  THEN RAISE EXCEPTION 'Troca para histórico mudou indevidamente a quitação'; END IF;

  INSERT INTO axora_beta.finance_provision_occurrences(rule_id,workspace_id,sequence_no,due_date,planned_value,status,payment_date,paid_value)
    VALUES(rule_id,wid,2,current_date,50,'paid',current_date,50) RETURNING id INTO occurrence_id;
  INSERT INTO axora_beta.finance_movements(workspace_id,provision_occurrence_id,movement_date,description,value,category,competence,classification,allocation_value,fixed_variable)
    VALUES(wid,occurrence_id,current_date,'Sem carteira',50,'Outros',to_char(current_date,'MM/YYYY'),'SAÍDA',0,'FIXO')
    RETURNING id INTO movement_id;
  expected:=jsonb_build_object('description','Sem carteira','category','Outros','movement_date',current_date,'value','50');
  out_json:=axora_beta.axora_family_edit_paid_record(wid,uid,movement_id,occurrence_id,expected,'Sem carteira','Teste',current_date,55);
  IF (out_json->>'wallet_delta')::numeric<>0 OR
     (SELECT sum(manual_balance) FROM axora_beta.finance_bank_accounts WHERE id IN (a1,a2))<>271.05
    THEN RAISE EXCEPTION 'Item histórico alterou carteira'; END IF;
END;
$smoke$;
ROLLBACK;
