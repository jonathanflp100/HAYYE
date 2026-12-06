# Painel Admin

Cole o bloco abaixo inteiro num SEGUNDO app do Google AI Studio. Usa o mesmo Supabase.
Só entra quem tem `is_admin = true`; o banco bloqueia o resto mesmo que alguém burle a tela.

```text
Crie o HAYYE Admin, painel web administrativo (desktop first, responsivo) da plataforma HAYYE de saúde integrativa. Português do Brasil, moeda R$.

STACK: React + TypeScript + Vite + Tailwind + shadcn/ui + recharts + @tanstack/react-table. Supabase via VITE_SUPABASE_URL e VITE_SUPABASE_ANON_KEY. Não crie tabelas: o banco já existe e o RLS libera tudo para admins.
VISUAL: sidebar verde floresta #163A2B com logo HAYYE dourado (#C9A35A), conteúdo em fundo #FBF8F2, cards brancos, títulos em Playfair Display, textos em Inter.

ACESSO: login por e-mail/senha. Após login, ler profiles.is_admin; se false, mostrar "Acesso restrito" e sair.

MÓDULOS (um item de menu cada)
1. Dashboard: RPC admin_dashboard(p_from date, p_to date) devolve jsonb com users_total, new_users, orders_paid, revenue, avg_ticket, commissions_pending, commissions_available, pending_professionals, pending_testimonials, low_stock, sales_by_day [{day, revenue}], top_products [{name, qty}]. Cards + gráfico de linha + tabela.
2. Usuários: tabela profiles com busca e filtros (role, professional_status, account_status). Detalhe: dados, indicador direto (referred_by, só 1 nível), indicados diretos, pedidos, comissões. Ações: suspender/reativar (update account_status), alterar role. Correção de indicador SOMENTE via RPC admin_change_referrer(p_user_id, p_new_referrer, p_reason), com motivo obrigatório.
3. Aprovação de profissionais: lista de professional_applications com status 'pendente', ver documento (signed URL do bucket professional-docs), aprovar ou recusar com motivo via RPC admin_review_professional(p_user_id, p_approve, p_reason).
4. Produtos: CRUD de products (sku, name, slug, description, ingredients, usage_info, category_id, images com upload no bucket product-images, badge, is_featured, is_new, active, stock, public_price, commission_eligible). O preço profissional fica na tabela product_prices (product_id, professional_price): editar no mesmo formulário com upsert. CRUD de categories. Histórico de preços em product_price_history (somente leitura, o banco grava sozinho). CRUD de coupons (code, percent_off, amount_off, valid_until, max_uses, active).
5. Pedidos: tabela orders com filtros por status e data, detalhe com itens, endereço, pagamento e order_status_history. Mudar status SOMENTE via RPC admin_set_order_status(p_order_id, p_status, p_note) — ao virar 'pago' o banco gera a comissão; ao virar 'cancelado' ou 'devolvido' o banco estorna. Campo código de rastreio.
6. Comissões:
   - Regras: CRUD de commission_rules (scope 'global'|'category'|'product', category_id, product_id, percent, starts_at, ends_at, active). Explicar na tela: prioridade produto > categoria > global; só o indicador direto recebe.
   - Lançamentos: tabela commissions com filtros por status, beneficiário e período; botão Liberar comissões vencidas (RPC admin_release_commissions()); ajuste manual com motivo obrigatório via RPC admin_adjust_commission(p_id, p_amount, p_reason).
   - Saques: commission_payouts com status 'solicitado'|'pago'|'recusado', botão Marcar como pago via RPC admin_mark_payout(p_id, p_status, p_note).
7. Rewards: CRUD de reward_tiers (name, sort_order, min_purchases, min_new_buyers, min_repurchase_clients, icon), reward_campaigns (name, starts_at, ends_at, active), achievements, rewards (prêmios com image_url, min_tier_id e stock). Resgates em reward_redemptions: aprovar, enviar, entregar.
8. Conteúdos: CRUD de contents (capa no bucket content-covers, link YouTube, published).
9. Histórias (moderação): fila de testimonials 'pendente' com mídia (signed URL do bucket testimonials), consentimentos visíveis, ações via RPC admin_moderate_testimonial(p_id, p_status 'aprovado'|'reprovado'|'ajuste', p_note), marcar destaque. Aba de denúncias (testimonial_reports). Checklist na tela: sem promessa de cura, sem alegação terapêutica, sem dados de terceiros.
10. Meu cuidado: CRUD de questionnaires (editor de perguntas em jsonb), lista de questionnaire_responses, criar care_plans e care_plan_items para cada usuário.
11. HAYYE Care: CRUD de care_professionals, gerador de horários (care_slots) por semana, lista de appointments com mudança de status.
12. Assistente IA: CRUD de kb_documents (título, tipo, arquivo no bucket knowledge-base, approved, version), lista de conversas e mensagens marcadas como sem resposta.
13. Configurações: tabela app_settings (key, value jsonb): commission_release_days, commission_on_professional_purchases (boolean, vem false), min_payout, shipping_flat, free_shipping_from, support_whatsapp.
14. Auditoria: tabela audit_logs somente leitura com filtros.
15. Leads do site: tabela site_leads (name, email, phone, interest, message, ref_code, status 'novo'|'em_contato'|'convertido'|'descartado'), com botão de WhatsApp para o telefone e mudança de status. Textos do site: editar em app_settings as chaves site_hero_title, site_hero_subtitle, site_about, site_doctor_bio e app_url.

GERAL: exportar CSV em toda tabela, paginação, confirmação antes de ações de dinheiro, toasts, skeletons, estados vazios.
```
