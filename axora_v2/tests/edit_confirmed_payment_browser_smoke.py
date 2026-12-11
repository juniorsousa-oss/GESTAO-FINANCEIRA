"""Valida a tela Registros sem acessar contas ou dados reais."""
import os
import shutil
from playwright.sync_api import sync_playwright

URL = os.environ.get("AXORA_SMOKE_URL", "http://127.0.0.1:18081/")
CHROME = next((shutil.which(x) for x in ("chromium", "google-chrome", "chromium-browser")
               if shutil.which(x)), None)
assert CHROME
with sync_playwright() as playwright:
    browser = playwright.chromium.launch(executable_path=CHROME, headless=True, args=["--no-sandbox"])
    for width in (320, 390, 768, 1024, 1366):
        tab = browser.new_page(viewport={"width": width, "height": 860})
        tab.goto(URL, wait_until="domcontentloaded")
        tab.wait_for_function("typeof moduleTable==='function'")
        tab.evaluate("""() => {
          document.querySelector('#login').classList.add('hidden');
          document.querySelector('#workspace').classList.remove('hidden');
          me={id:12,display_name:'Principal',family_enabled:true,family_role:'principal',
              confirmed_record_edit:true,csrf:'test-only'};
          page='movements';
          snapshot={movements:[{id:901,provision_occurrence_id:409,movement_date:'2026-11-20',
            description:'Exemplo',value:91.05,classification:'SAÍDA',category:'Educação',
            competence:'11/2026',fixed_variable:'FIXO',allocation_value:0,visibility_label:'casal'}]};
          document.querySelector('#page-content').innerHTML=moduleTable('movements',snapshot.movements);
          window.__saved=[];
          financeCatalogItems=null;
          api=async(path,opts)=>{
            if(path==="/api/catalogs")return {items:[
              {kind:'category',name:'Moradia',active:true},
              {kind:'category',name:'Educação',active:false},
              {kind:'category',name:'Outra inativa',active:false},
              {kind:'responsible',name:'Pessoa A',active:true}]};
            if(!opts)return {details:{label:'privado',balance_mode:'wallet',costs:{1:91.05},
              payments:{1:91.05},sources:{11:91.05}},people:[{id:1,name:'Pessoa A'},{id:2,name:'Pessoa B'}],
              accounts:[{id:11,name:'Conta A',payer_profile_id:1},{id:12,name:'Conta B',payer_profile_id:2}]};
            window.__saved.push({path,method:opts.method,body:JSON.parse(opts.body)});
            return {ok:true}};
          refresh=async()=>{};
        }""")
        menu = tab.locator(".movement-action-menu")
        trigger = menu.locator("summary")
        controls = menu.locator(".mini-btn")
        scope = tab.locator('.movements-table td[data-label="Visibilidade"]')
        assert scope.inner_text() == "Casal"
        assert controls.count() == 3 and not controls.first.is_visible()
        assert menu.locator('[data-family-action="set-visibility"]').get_attribute("data-label") == "casal"
        trigger.focus()
        trigger.press("Enter")
        assert trigger.get_attribute("aria-expanded") == "true"
        for button in controls.all():
            assert button.evaluate("""button => {
              const r = button.getBoundingClientRect();
              const hit = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
              return r.width > 0 && r.left >= 0 && r.right <= innerWidth &&
                     r.top >= 0 && r.bottom <= innerHeight &&
                     (hit === button || button.contains(hit));
            }"""), f"Ação cortada em {width}px: {button.inner_text()}"
        tab.keyboard.press("Escape")
        assert trigger.get_attribute("aria-expanded") == "false"
        assert trigger.evaluate("element => document.activeElement === element")
        trigger.click()
        tab.get_by_role("button", name="Editar pagamento confirmado").click()
        dialog = tab.locator("#editor-dialog")
        dialog.wait_for(state="visible")
        assert "O pagamento continua confirmado" in dialog.inner_text()
        assert tab.locator("#fld-value").input_value() == "91.05"
        category = dialog.locator("select#fld-category")
        category.locator('option[value="Moradia"]').wait_for(state="attached")
        assert category.input_value() == "Educação"
        assert category.locator('option[value="Outra inativa"]').count() == 0
        assert category.locator('option[value="Pessoa A"]').count() == 0
        category.select_option("Moradia")
        tab.locator("#fld-value").fill("98.40")
        dialog.get_by_role("button", name="Salvar registro").click()
        dialog.wait_for(state="hidden")
        assert tab.evaluate("window.__saved") == [{
            "path": "/api/family/movements/901/confirmed", "method": "PATCH",
            "body": {"description": "Exemplo", "category": "Moradia", "value": "98.40",
                     "movement_date": "2026-11-20", "occurrence_id": 409,
                     "expected": {"description": "Exemplo", "category": "Educação", "value": 91.05,
                                  "movement_date": "2026-11-20"}}}]
        trigger.click()
        tab.get_by_role("button", name="Editar pagamento confirmado").click()
        dialog.locator("#confirmed-payment-details summary").click()
        dialog.locator('[name="confirmed_change_allocation"]').wait_for(state="visible")
        dialog.locator('[name="confirmed_change_allocation"]').check()
        dialog.locator('[name="confirmed_label"]').select_option("casal")
        dialog.get_by_role("spinbutton", name="Rateio Pessoa A").fill("30")
        dialog.get_by_role("spinbutton", name="Rateio Pessoa B").fill("61.05")
        dialog.get_by_role("spinbutton", name="Débito em Conta A").fill("")
        dialog.get_by_role("spinbutton", name="Débito em Conta B").fill("91.05")
        dialog.get_by_role("button", name="Salvar registro").click()
        dialog.wait_for(state="hidden")
        plan = tab.evaluate("window.__saved.at(-1).body.plan")
        assert plan["label"] == "casal"
        assert plan["costs"] == [{"profile_id": 1, "amount": "30"}, {"profile_id": 2, "amount": "61.05"}]
        assert plan["sources"] == [{"account_id": 12, "profile_id": 2, "amount": "91.05"}]
        assert plan["payments"] == [{"profile_id": 2, "amount": "91.05"}]
        tab.evaluate("""() => {
          me.family_role='conjuge'; me.confirmed_record_edit=false;
          document.querySelector('#page-content').innerHTML=moduleTable('movements',snapshot.movements);
        }""")
        assert tab.get_by_role("button", name="Editar pagamento confirmado").count() == 0
        assert tab.locator('[data-family-action="set-visibility"]').count() == 0
        assert scope.inner_text() == "Casal"
        print(f"Edição de quitação no Chromium {width}px: OK")
        tab.close()
