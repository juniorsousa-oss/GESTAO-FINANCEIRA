BEGIN;
CREATE TABLE axora_beta.finance_paid_record_edits (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  workspace_id uuid NOT NULL REFERENCES axora_beta.finance_workspaces(id),
  occurrence_id bigint NOT NULL REFERENCES axora_beta.finance_provision_occurrences(id),
  movement_id bigint NOT NULL,
  actor_user_id bigint NOT NULL REFERENCES axora_beta.finance_users(id),
  before_data jsonb NOT NULL,
  after_data jsonb NOT NULL,
  edited_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE axora_beta.finance_paid_record_edits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON axora_beta.finance_paid_record_edits FROM PUBLIC,anon,authenticated;
GRANT INSERT,SELECT ON axora_beta.finance_paid_record_edits TO service_role;
GRANT USAGE,SELECT ON SEQUENCE axora_beta.finance_paid_record_edits_id_seq TO service_role;

-- Divide centavos por maior resto, mantendo as proporções e um desempate estável.
CREATE FUNCTION axora_beta.axora_resize_paid_split(p_weights jsonb,p_amount numeric)
RETURNS TABLE(part_id bigint, amount numeric) LANGUAGE sql IMMUTABLE SECURITY INVOKER
SET search_path = '' AS $f$
WITH weights AS (
  SELECT key::bigint k, value::numeric w FROM jsonb_each_text(p_weights)
), quotas AS (
  SELECT k,w*p_amount*100/nullif(sum(w) over (),0) AS exact_cents FROM weights
), ranked AS (
  SELECT k, floor(exact_cents) AS cents,
    row_number() OVER (ORDER BY exact_cents-floor(exact_cents) DESC,k) AS i,
    sum(floor(exact_cents)) OVER () AS cents_sum FROM quotas
)
SELECT k, (cents+CASE WHEN i<=p_amount*100-cents_sum THEN 1 ELSE 0 END)/100 FROM ranked;
$f$;
REVOKE ALL ON FUNCTION axora_beta.axora_resize_paid_split(jsonb,numeric) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION axora_beta.axora_resize_paid_split(jsonb,numeric) TO service_role;

CREATE FUNCTION axora_beta.axora_paid_record_details(p_workspace_id uuid,p_movement_id bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $f$
 SELECT jsonb_build_object(
  'costs', coalesce((SELECT jsonb_object_agg(c.profile_id,c.amount)
     FROM axora_beta.finance_family_cost_allocations c WHERE c.workspace_id=p_workspace_id AND c.movement_id=p_movement_id),'{}'::jsonb),
  'payments', coalesce((SELECT jsonb_object_agg(p.payer_profile_id,p.amount)
     FROM axora_beta.finance_family_payment_allocations p WHERE p.workspace_id=p_workspace_id AND p.movement_id=p_movement_id),'{}'::jsonb),
  'sources', coalesce((SELECT jsonb_object_agg(s.account_id,s.amount)
     FROM axora_beta.finance_family_balance_debit_sources s WHERE s.workspace_id=p_workspace_id AND s.movement_id=p_movement_id),'{}'::jsonb),
  'balance_mode', CASE WHEN EXISTS(SELECT 1 FROM axora_beta.finance_family_balance_debits d
     WHERE d.workspace_id=p_workspace_id AND d.movement_id=p_movement_id) THEN 'wallet' ELSE 'none' END,
  'label', coalesce((SELECT v.label FROM axora_beta.finance_family_visibility v
     WHERE v.workspace_id=p_workspace_id AND v.resource_id=p_movement_id AND v.resource_type='registro'),'privado')
 );
$f$;
REVOKE ALL ON FUNCTION axora_beta.axora_paid_record_details(uuid,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION axora_beta.axora_paid_record_details(uuid,bigint) TO service_role;

CREATE FUNCTION axora_beta.axora_family_edit_paid_record(
  p_workspace_id uuid,p_actor_id bigint,p_movement_id bigint,p_occurrence_id bigint,
  p_expected jsonb,p_description text,p_category text,p_date date,p_amount numeric,
  p_plan jsonb DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='axora_beta','pg_temp' AS $fn$
DECLARE
  m finance_movements%ROWTYPE;
  o finance_provision_occurrences%ROWTYPE;
  r finance_provision_rules%ROWTYPE;
  old_fields jsonb; new_fields jsonb;
  costs_old jsonb; pay_old jsonb; sources_old jsonb;
  costs_new jsonb; pay_new jsonb; sources_new jsonb;
  debit_total numeric; sources_count integer; observed integer;
  wallet_delta numeric := 0; change_money boolean; change_date boolean;
  entry record; after_balance numeric;
  previous_details jsonb; advanced boolean; new_label text; old_request uuid;
BEGIN
  PERFORM axora_beta.axora_family_validate_actor(p_workspace_id,p_actor_id);
  IF NOT EXISTS (
    SELECT 1 FROM finance_workspaces w JOIN finance_family_profiles f
    ON f.workspace_id=w.id AND f.linked_user_id=p_actor_id AND f.active AND f.relationship='principal'
    JOIN finance_users u ON u.id=p_actor_id AND u.is_active
    WHERE w.id=p_workspace_id AND w.is_active AND w.created_by=p_actor_id
  ) THEN RAISE EXCEPTION 'Somente o titular pode editar pagamento confirmado'; END IF;
  IF p_movement_id IS NULL OR p_movement_id<1 OR p_occurrence_id IS NULL OR p_occurrence_id<1
    OR p_amount IS NULL OR p_amount<=0 OR p_amount>999999999999.99 OR p_amount<>round(p_amount,2)
    OR p_date IS NULL OR p_date NOT BETWEEN DATE '1900-01-01' AND DATE '2200-12-31'
    OR p_description IS NULL OR length(btrim(p_description)) NOT BETWEEN 1 AND 240
    OR p_category IS NULL OR length(btrim(p_category)) NOT BETWEEN 1 AND 240
    OR jsonb_typeof(p_expected) IS DISTINCT FROM 'object'
  THEN RAISE EXCEPTION 'Dados da edição inválidos'; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('axora-reverse:'||p_workspace_id::text||':'||p_occurrence_id::text,0));
  SELECT * INTO o FROM finance_provision_occurrences WHERE id=p_occurrence_id AND workspace_id=p_workspace_id FOR UPDATE;
  IF NOT FOUND OR o.status<>'paid' THEN RAISE EXCEPTION 'Pagamento confirmado não localizado'; END IF;
  SELECT * INTO m FROM finance_movements WHERE id=p_movement_id AND workspace_id=p_workspace_id
    AND provision_occurrence_id=p_occurrence_id FOR UPDATE;
  IF NOT FOUND OR m.classification<>'SAÍDA' OR m.value IS DISTINCT FROM o.paid_value
    OR m.movement_date IS DISTINCT FROM o.payment_date OR m.value<=0
  THEN RAISE EXCEPTION 'Pagamento e registro não conferem; nenhuma alteração foi feita'; END IF;
  SELECT * INTO r FROM finance_provision_rules WHERE id=o.rule_id AND workspace_id=p_workspace_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Regra de provisão não localizada'; END IF;
  old_fields:=jsonb_build_object('description',m.description,'category',m.category,'movement_date',m.movement_date,'value',m.value);
  new_fields:=jsonb_build_object('description',btrim(p_description),'category',btrim(p_category),'movement_date',p_date,'value',p_amount);
  IF (p_expected - 'value') IS DISTINCT FROM (old_fields - 'value')
    OR (p_expected->>'value')::numeric IS DISTINCT FROM m.value THEN RAISE EXCEPTION 'O registro mudou em outra tela. Atualize antes de editar'; END IF;
  previous_details:=axora_paid_record_details(p_workspace_id,m.id);
  advanced:=p_plan IS NOT NULL AND p_plan ? 'costs';
  new_label:=p_plan->>'label';
  IF p_plan IS NOT NULL AND (jsonb_typeof(p_plan) IS DISTINCT FROM 'object'
    OR (p_plan->'expected') IS DISTINCT FROM previous_details
    OR (new_label IS NOT NULL AND new_label NOT IN ('privado','casal','familia'))) THEN
    RAISE EXCEPTION 'As informações da quitação mudaram. Reabra a edição';
  END IF;
  IF old_fields=new_fields AND p_plan IS NULL THEN RETURN jsonb_build_object('ok',true,'movement_id',m.id,'wallet_delta',0); END IF;
  change_money:=p_amount<>m.value;
  change_date:=p_date<>m.movement_date;
  IF (change_money OR change_date OR advanced) AND EXISTS(SELECT 1 FROM finance_bank_transactions
       WHERE workspace_id=p_workspace_id AND (movement_id=m.id OR provision_occurrence_id=o.id))
    THEN RAISE EXCEPTION 'Desfaça a conciliação antes de alterar valor ou data'; END IF;
  IF change_money AND EXISTS(SELECT 1 FROM finance_debts
      WHERE workspace_id=p_workspace_id AND linked_provision_rule_id=o.rule_id)
    THEN RAISE EXCEPTION 'O valor desta parcela deve ser corrigido na dívida vinculada'; END IF;

  IF advanced THEN
    IF coalesce(m.allocation_value,0)<>0 OR EXISTS(SELECT 1 FROM finance_family_balance_credits
      WHERE workspace_id=p_workspace_id AND movement_id=m.id)
    THEN RAISE EXCEPTION 'Este lançamento tem um rateio legado ou crédito incompatível'; END IF;
    IF jsonb_typeof(p_plan->'costs') IS DISTINCT FROM 'array'
       OR jsonb_typeof(p_plan->'payments') IS DISTINCT FROM 'array'
       OR (p_plan->'sources' IS NOT NULL AND jsonb_typeof(p_plan->'sources') IS DISTINCT FROM 'array')
    THEN RAISE EXCEPTION 'Informações do rateio inválidas'; END IF;

    SELECT d.amount,d.request_id INTO debit_total,old_request FROM finance_family_balance_debits d
      WHERE d.workspace_id=p_workspace_id AND d.movement_id=m.id;
    SELECT count(*),coalesce(sum(amount),0) INTO sources_count,after_balance FROM finance_family_balance_debit_sources
      WHERE workspace_id=p_workspace_id AND movement_id=m.id;
    IF (debit_total IS NULL AND sources_count<>0) OR
       (debit_total IS NOT NULL AND (debit_total<>m.value OR sources_count=0 OR after_balance<>m.value))
      THEN RAISE EXCEPTION 'Rateios e saldo de origem não conferem com o pagamento'; END IF;

    PERFORM a.id FROM finance_bank_accounts a WHERE a.workspace_id=p_workspace_id AND a.id IN (
      SELECT account_id FROM finance_family_balance_debit_sources WHERE workspace_id=p_workspace_id AND movement_id=m.id
      UNION SELECT x.account_id FROM jsonb_to_recordset(coalesce(p_plan->'sources','[]')) AS x(account_id bigint))
      ORDER BY a.id FOR UPDATE;
    IF EXISTS(SELECT 1 FROM finance_family_balance_debit_sources s
      LEFT JOIN finance_bank_accounts a ON a.workspace_id=s.workspace_id AND a.id=s.account_id
      WHERE s.workspace_id=p_workspace_id AND s.movement_id=m.id AND (
        a.id IS NULL OR a.connection_status IS DISTINCT FROM 'manual' OR a.pluggy_item_id IS NOT NULL
        OR a.pluggy_account_id IS NOT NULL OR a.manual_balance IS NULL OR a.manual_balance+s.amount>999999999999.99))
      THEN RAISE EXCEPTION 'Uma conta de origem não está disponível para correção'; END IF;
    UPDATE finance_bank_accounts a SET manual_balance=a.manual_balance+s.amount
      FROM finance_family_balance_debit_sources s
      WHERE s.workspace_id=p_workspace_id AND s.movement_id=m.id AND a.workspace_id=s.workspace_id AND a.id=s.account_id;
    DELETE FROM finance_family_balance_debit_sources WHERE workspace_id=p_workspace_id AND movement_id=m.id;
    DELETE FROM finance_family_balance_debits WHERE workspace_id=p_workspace_id AND movement_id=m.id;
    DELETE FROM finance_family_cost_allocations WHERE workspace_id=p_workspace_id AND movement_id=m.id;
    DELETE FROM finance_family_payment_allocations WHERE workspace_id=p_workspace_id AND movement_id=m.id;
    -- O alocador validado lê o novo total dentro desta mesma transação.
    UPDATE finance_movements SET value=p_amount WHERE workspace_id=p_workspace_id AND id=m.id;
    PERFORM axora_family_allocate(p_workspace_id,m.id,p_plan->'costs',p_plan->'payments');
    wallet_delta:=coalesce(debit_total,0);
    IF p_plan ? 'sources' THEN
      PERFORM axora_family_apply_wallet_debits(p_workspace_id,p_actor_id,
        coalesce(old_request,gen_random_uuid()),m.id,p_amount,p_plan->'payments',p_plan->'sources');
      wallet_delta:=wallet_delta-p_amount;
    END IF;
  ELSIF change_money THEN
    IF EXISTS(SELECT 1 FROM finance_family_balance_credits WHERE workspace_id=p_workspace_id AND movement_id=m.id)
      OR coalesce(m.allocation_value,0)<>0
      THEN RAISE EXCEPTION 'Este lançamento tem um rateio legado ou crédito incompatível'; END IF;
    SELECT coalesce(jsonb_object_agg(id,amount),'{}') INTO costs_old
      FROM finance_family_cost_allocations WHERE workspace_id=p_workspace_id AND movement_id=m.id;
    SELECT coalesce(jsonb_object_agg(payer_profile_id,amount),'{}') INTO pay_old
      FROM finance_family_payment_allocations WHERE workspace_id=p_workspace_id AND movement_id=m.id;
    SELECT coalesce(jsonb_object_agg(account_id,amount),'{}'),count(*) INTO sources_old,sources_count
      FROM finance_family_balance_debit_sources WHERE workspace_id=p_workspace_id AND movement_id=m.id;
    SELECT amount INTO debit_total FROM finance_family_balance_debits WHERE workspace_id=p_workspace_id AND movement_id=m.id;
    IF (costs_old<>'{}' AND (SELECT sum(value::numeric) FROM jsonb_each_text(costs_old))<>m.value)
      OR (pay_old<>'{}' AND (SELECT sum(value::numeric) FROM jsonb_each_text(pay_old))<>m.value)
      OR (debit_total IS NULL AND sources_count<>0)
      OR (debit_total IS NOT NULL AND (debit_total<>m.value OR sources_count=0
          OR (SELECT sum(value::numeric) FROM jsonb_each_text(sources_old)) IS DISTINCT FROM m.value))
      THEN RAISE EXCEPTION 'Rateios e saldo de origem não conferem com o pagamento'; END IF;
    SELECT coalesce(jsonb_object_agg(part_id,amount),'{}') INTO costs_new FROM axora_resize_paid_split(costs_old,p_amount);
    IF debit_total IS NOT NULL THEN
      IF pay_old='{}' OR EXISTS(
        SELECT 1 FROM (SELECT payer_profile_id,sum(amount) amount FROM finance_family_balance_debit_sources
            WHERE workspace_id=p_workspace_id AND movement_id=m.id GROUP BY payer_profile_id) s
        FULL JOIN jsonb_each_text(pay_old) p ON p.key=s.payer_profile_id::text
        WHERE s.amount IS DISTINCT FROM p.value::numeric)
        THEN RAISE EXCEPTION 'As contas debitadas não conferem com os pagadores'; END IF;
      SELECT jsonb_object_agg(part_id,amount) INTO sources_new FROM axora_resize_paid_split(sources_old,p_amount);
      SELECT jsonb_object_agg(payer_profile_id,amount) INTO pay_new
      FROM (SELECT payer_profile_id,sum((sources_new->>account_id::text)::numeric) amount
        FROM finance_family_balance_debit_sources WHERE workspace_id=p_workspace_id AND movement_id=m.id
        GROUP BY payer_profile_id) grouped;
      IF EXISTS(SELECT 1 FROM jsonb_each_text(sources_new) WHERE value::numeric<=0)
        THEN RAISE EXCEPTION 'Valor insuficiente para manter a divisão entre as contas'; END IF;
      PERFORM a.id FROM finance_bank_accounts a
        JOIN finance_family_balance_debit_sources s ON a.id=s.account_id AND a.workspace_id=s.workspace_id
        WHERE s.workspace_id=p_workspace_id AND s.movement_id=m.id ORDER BY a.id FOR UPDATE OF a;
      observed:=0;
      FOR entry IN SELECT s.account_id,s.amount old_amount,(sources_new->>s.account_id::text)::numeric new_amount,a.manual_balance
        FROM finance_family_balance_debit_sources s
        JOIN finance_bank_accounts a ON a.id=s.account_id AND a.workspace_id=s.workspace_id
        JOIN finance_bank_holders h ON h.id=a.holder_id AND h.workspace_id=a.workspace_id
        WHERE s.workspace_id=p_workspace_id AND s.movement_id=m.id AND h.family_profile_id=s.payer_profile_id
          AND a.connection_status='manual' AND a.pluggy_account_id IS NULL AND a.pluggy_item_id IS NULL AND a.manual_balance IS NOT NULL
        ORDER BY s.account_id
      LOOP
        after_balance:=entry.manual_balance+entry.old_amount-entry.new_amount;
        IF after_balance NOT BETWEEN 0 AND 999999999999.99 THEN RAISE EXCEPTION 'Saldo insuficiente para corrigir o valor'; END IF;
        UPDATE finance_bank_accounts SET manual_balance=after_balance WHERE workspace_id=p_workspace_id AND id=entry.account_id;
        UPDATE finance_family_balance_debit_sources SET amount=entry.new_amount
          WHERE workspace_id=p_workspace_id AND movement_id=m.id AND account_id=entry.account_id;
        observed:=observed+1;
      END LOOP;
      IF observed<>sources_count THEN RAISE EXCEPTION 'Uma conta de origem não está disponível para correção'; END IF;
      UPDATE finance_family_balance_debits SET amount=p_amount WHERE workspace_id=p_workspace_id AND movement_id=m.id;
      wallet_delta:=m.value-p_amount;
    ELSE
      SELECT coalesce(jsonb_object_agg(part_id,amount),'{}') INTO pay_new FROM axora_resize_paid_split(pay_old,p_amount);
    END IF;
    IF EXISTS(SELECT 1 FROM jsonb_each_text(pay_new) WHERE value::numeric<=0)
      THEN RAISE EXCEPTION 'Valor insuficiente para manter os pagadores originais'; END IF;
    UPDATE finance_family_cost_allocations c SET amount=(costs_new->>c.id::text)::numeric
      WHERE c.workspace_id=p_workspace_id AND c.movement_id=m.id;
    UPDATE finance_family_payment_allocations p SET amount=(pay_new->>p.payer_profile_id::text)::numeric
      WHERE p.workspace_id=p_workspace_id AND p.movement_id=m.id;
  END IF;

  -- Só altera a referência quando ela ainda vem deste pagamento, sem mexer no histórico anterior.
  IF (change_money OR change_date) AND coalesce(o.value_mode_override,r.value_mode)='variable'
    AND NOT EXISTS(SELECT 1 FROM finance_provision_occurrences later WHERE later.workspace_id=p_workspace_id
                    AND later.rule_id=o.rule_id AND later.sequence_no>o.sequence_no AND later.status='paid')
  THEN
    IF r.last_paid_value IS DISTINCT FROM m.value OR r.last_paid_at IS DISTINCT FROM o.payment_date
      OR (r.value_mode='variable' AND r.planned_value IS DISTINCT FROM m.value)
      THEN RAISE EXCEPTION 'A referência da provisão variável foi alterada; revise antes de corrigir'; END IF;
    UPDATE finance_provision_rules SET last_paid_value=p_amount,last_paid_at=p_date,
      planned_value=CASE WHEN value_mode='variable' THEN p_amount ELSE planned_value END
      WHERE workspace_id=p_workspace_id AND id=o.rule_id;
    IF change_money THEN
      UPDATE finance_provision_revisions SET planned_value=p_amount
        WHERE workspace_id=p_workspace_id AND rule_id=o.rule_id AND value_mode='variable' AND planned_value=m.value;
      UPDATE finance_provision_occurrences SET planned_value=p_amount
        WHERE workspace_id=p_workspace_id AND rule_id=o.rule_id AND sequence_no>o.sequence_no
          AND status='open' AND coalesce(value_mode_override,r.value_mode)='variable' AND planned_value=m.value;
    END IF;
  END IF;
  UPDATE finance_movements SET description=btrim(p_description),category=btrim(p_category),
    movement_date=p_date,competence=CASE WHEN change_date THEN to_char(p_date,'MM/YYYY') ELSE competence END,value=p_amount
    WHERE workspace_id=p_workspace_id AND id=m.id;
  UPDATE finance_provision_occurrences SET payment_date=p_date,paid_value=p_amount
    WHERE workspace_id=p_workspace_id AND id=o.id;
  IF new_label IS NOT NULL AND new_label IS DISTINCT FROM previous_details->>'label' THEN
    PERFORM axora_family_set_visibility(p_workspace_id,p_actor_id,'registro',m.id,new_label,'{}'::bigint[]);
  END IF;
  INSERT INTO finance_paid_record_edits(workspace_id,occurrence_id,movement_id,actor_user_id,before_data,after_data)
    VALUES(p_workspace_id,o.id,m.id,p_actor_id,
      old_fields||previous_details,
      new_fields||axora_paid_record_details(p_workspace_id,m.id)||jsonb_build_object('wallet_delta',wallet_delta));
  RETURN jsonb_build_object('ok',true,'movement_id',m.id,'wallet_delta',wallet_delta);
END;
$fn$;
REVOKE ALL ON FUNCTION axora_beta.axora_family_edit_paid_record(uuid,bigint,bigint,bigint,jsonb,text,text,date,numeric,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION axora_beta.axora_family_edit_paid_record(uuid,bigint,bigint,bigint,jsonb,text,text,date,numeric,jsonb) TO service_role;
COMMIT;
