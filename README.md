# HAYYE — Saúde integrativa. Vida plena.

Plataforma de saúde integrativa: loja, indicação direta com comissão (sem multinível), HAYYE Rewards para profissionais, acompanhamento, conteúdos, assistente de IA e consultas.

São **3 apps feitos no Google AI Studio** ligados a **1 backend no Supabase**:

| Parte | O que é | Onde |
| --- | --- | --- |
| App PWA | App do cliente, instalável no celular | AI Studio (app 1) |
| Painel Admin | Produtos, pedidos, comissões, Rewards, moderação | AI Studio (app 2) |
| Site público | Vitrine da marca, produtos, regras de indicação e prêmios do Rewards | AI Studio (app 3) |
| Banco | Tabelas, regras de preço e comissão, permissões | `supabase/` |

Regra que não muda: **comissão só para o indicador direto, permanente, sem multinível.** Preço e comissão são calculados no banco, nunca no app.

## Estrutura

```
supabase/
  01_schema.sql          banco completo (rodar primeiro)
  02_site_publico.sql    libera ao site os prêmios, histórias autorizadas e formulário
  03_ajustes_painel.sql  rastreio e observação nos resgates de prêmios
  04_rewards_premios_conquistas.sql  tipos de prêmio (placa, troféu, viagem...), conquistas automáticas e fechamento de campanha
  05_academy_cursos.sql  HAYYE Academy: cursos por nível, aprovação por ser aluno, venda de cursos
  06_ajustes_apps.sql    compatibilidade com os nomes de campo usados pelo painel do AI Studio
  07_ajustes_academy.sql campos que as telas da Academy do painel usam
  00_banco_completo.sql  os arquivos 01 a 07 juntos, para rodar de uma vez num projeto novo
prompts/
  01_app_fase1_base.md                     app: login, loja, carrinho, pedidos, perfil
  02_app_fase2_indicacoes_rewards.md       app: indicações e Rewards
  03_app_fase3_cuidado_conteudos_historias.md
  04_app_fase4_assistente_care.md
  05_painel_admin.md
  06_site_publico.md
  07_ajustes_rewards_premios.md            painel, app e site usando os prêmios e conquistas novos
  08_academy_cursos.md                     telas da Academy no app, no painel e no site
docs/
  ESSENTIA_especificacao_v1.2.pdf   especificação original
  mockup_app.jpg                    referência visual
```

## Ordem de execução

1. **Supabase:** criar o projeto, abrir o SQL Editor e rodar, na ordem, `supabase/01_schema.sql`, `02_site_publico.sql`, `03_ajustes_painel.sql`, `04_rewards_premios_conquistas.sql` e `05_academy_cursos.sql`. Em Authentication, ligar login por e-mail. Copiar `Project URL` e `anon key`.
2. **App PWA, Fase 1:** app novo no AI Studio, colar `prompts/01_app_fase1_base.md` inteiro. Em Secrets, colocar `VITE_SUPABASE_URL` e `VITE_SUPABASE_ANON_KEY`.
3. **Primeiro admin:** criar sua conta pelo app e rodar no SQL Editor:
   `update profiles set is_admin = true where email = 'seu@email.com';`
4. **Painel Admin:** segundo app no AI Studio, colar `prompts/05_painel_admin.md`. Cadastrar categorias, produtos, preços, níveis e prêmios.
5. **Site público:** terceiro app no AI Studio, colar `prompts/06_site_publico.md`.
6. **Pagamento (Mercado Pago):** Edge Functions `mp-checkout` e `mp-webhook` (ainda a fazer).
7. **App, Fases 2 a 4:** colar os prompts seguintes no mesmo app, um por vez, testando entre eles.

Cole cada prompt inteiro de uma vez, mas **nunca junte vários prompts numa mensagem só**.

## Repositórios dos apps

Sugestão: exportar cada app do AI Studio para o seu próprio repositório (`HAYYE-app`, `HAYYE-admin`, `HAYYE-site`). Este repositório guarda o banco, os prompts e a documentação.

## Testes antes de lançar

- [ ] B se cadastra pelo link de A: no painel, B aparece com indicador A
- [ ] B compra e o pedido vira pago: A recebe comissão pendente
- [ ] B indica C, C compra: B recebe, A não recebe nada
- [ ] Pedido de C cancelado: comissão de B vira estornada
- [ ] Profissional aprovada vê preço profissional; cliente comum nunca vê
- [ ] Rewards aparece só para profissional aprovado
- [ ] Usuário comum não vê pedidos, comissões ou dados de saúde de outro usuário
- [ ] História só aparece depois de aprovada; no site, só com autorização de publicidade
- [ ] Assistente se identifica como IA e recusa diagnóstico

As regras de indicação, comissão, estorno e preço já foram testadas num Postgres local.
