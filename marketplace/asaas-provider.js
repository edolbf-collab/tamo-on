(() => {
  'use strict';
  class AsaasProvider extends HTMLElement {
    connectedCallback() {
      if (this.childElementCount) return;
      this.innerHTML = `
        <img src="https://baas.asaas.com/selos/Servicos_financeiros_Asaas-Reduzida-Positivo.svg?id=4f3502b0-7ea9-49cb-a9a1-205c5170e6a5"
             width="160" height="59" referrerpolicy="origin" alt="Serviços financeiros Asaas">
        <p>O Asaas presta os serviços financeiros. O Tâmo On fornece a plataforma de reservas.</p>
        <a href="/legal/servicos-financeiros-asaas.html" target="_blank" rel="noopener">Responsabilidades e atendimento do Asaas</a>`;
    }
  }
  customElements.define('asaas-provider', AsaasProvider);
})();
