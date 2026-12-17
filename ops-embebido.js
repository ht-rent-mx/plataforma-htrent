/* =====================================================================
   Operaciones unificada · modo "embebido" · 17-dic-2026
   Gestión (operaciones.html), Patio (campo.html), Taller (taller.html)
   y Caseta (movimientos.html, desde fase 3)
   se muestran dentro de operacion.html. Cuando la página se abre con
   ?embebido=1 dentro de esa app:
     * se esconde su encabezado propio (la app ya tiene uno) y su "Volver";
     * las ligas a otras secciones se abren en la misma app, no fuera;
     * window.HT_verFicha(niv) abre la ficha de la unidad en la app.
   Abierta sola (sin ?embebido=1) la página funciona igual que siempre.
   ===================================================================== */
(() => {
  let emb = false;
  try{ emb = new URLSearchParams(location.search).get('embebido') === '1' && window.top !== window; }catch(_){}
  window.HT_EMBEBIDO = emb;
  window.HT_verFicha = niv => { if(emb && niv) window.parent.postMessage({ ht:'ficha', niv:String(niv) }, location.origin); };
  if(!emb) return;
  document.documentElement.classList.add('embebido', 'pag-' + (location.pathname.split('/').pop() || 'index').replace('.html',''));

  const css = document.createElement('style');
  css.textContent = `
    html.embebido body > #app > header .cinta,
    html.embebido body > #app > header .marca,
    html.embebido body > #app > header .modtit,
    html.embebido body > #app > header .quien,
    html.embebido body > #app > header .salir,
    html.embebido body > #app > header a.btn-prueba,
    html.embebido .migaja{display:none!important}
    html.embebido body > #app > header{border-bottom-width:3px}
    html.embebido body > #app > header .barra{padding-top:6px;padding-bottom:6px;min-height:0;justify-content:flex-end}
    html.embebido.pag-taller body > #app > header{display:none}
    html.embebido.pag-movimientos body > header{display:none}
    /* El modo entrenamiento se prende y apaga una sola vez, arriba en la app */
    html.embebido #btnPrueba, html.embebido #salirPrueba, html.embebido #borrarPruebas,
    html.embebido #franjaPrueba, html.embebido .cinta-prueba, html.embebido #cintaPrueba{display:none!important}
    html.embebido main{padding-top:16px}
    .ver-ficha{display:none}
    html.embebido .ver-ficha:not([hidden]){display:inline-block;margin-right:8px}
  `;
  document.head.appendChild(css);

  const SECCION = { 'operaciones.html':'gestion', 'campo.html':'patio', 'taller.html':'taller', 'operacion.html':'buscar', 'movimientos.html':'caseta' };
  document.addEventListener('click', ev => {
    const a = ev.target.closest && ev.target.closest('a[href]');
    if(!a || a.target === '_blank') return;
    let u; try{ u = new URL(a.getAttribute('href'), location.href); }catch(_){ return; }
    if(u.origin !== location.origin) return;
    const pag = u.pathname.split('/').pop() || 'index.html';
    if(pag === location.pathname.split('/').pop() && (u.hash || a.getAttribute('href').startsWith('#'))) return;
    const sec = SECCION[pag];
    ev.preventDefault();
    if(sec){
      u.searchParams.delete('v'); u.searchParams.delete('embebido');
      window.parent.postMessage({ ht:'ir', sec, query:u.searchParams.toString() }, location.origin);
    } else {
      window.top.location.href = u.href;   // index.html u otra página: sale de la app
    }
  }, true);
})();
