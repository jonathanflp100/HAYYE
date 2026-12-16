# Ajuste do Rewards — tipos de prêmio, conquistas e campanhas

Antes: rodar `supabase/04_rewards_premios_conquistas.sql` no Supabase.

## No app do PAINEL ADMIN (cole no AI Studio)

```text
Atualize o módulo Rewards do painel para os novos campos do banco. Não crie tabelas.
1. Prêmios (tabela rewards): adicionar no formulário
   - kind (select): produto, kit, cupom, placa, trofeu, certificado, treinamento, evento, experiencia, viagem — com ícone por tipo na lista.
   - delivery_mode (select): 'resgate' (o profissional resgata no app) ou 'campanha' (entregue no fim da campanha a quem fechou no nível). Mostrar uma explicação curta embaixo do campo.
   - campaign_id (select de reward_campaigns, opcional: vazio = vale para qualquer campanha), highlight (switch "destaque no site"), sort_order.
2. Campanhas (tabela reward_campaigns): adicionar description e banner_url (upload no bucket content-covers). Mostrar closed_at como status "Encerrada".
   - Botão "Fechar campanha" (só se closed_at for nulo e já tiver passado ends_at; confirmar antes) chamando RPC admin_close_campaign(p_campaign_id). Mostrar o retorno { professionals, prizes } num toast.
   - Aba "Resultado" da campanha: tabela campaign_results com nome do profissional (join profiles), nível (join reward_tiers), purchases, new_buyers, repurchase_clients, ranking, ordenada por ranking. Exportar CSV.
3. Conquistas (tabela achievements): adicionar criteria_type (select: primeira_compra, compras_valor, indicados_compradores, recompras, nivel_alcancado, manual), threshold (número), tier_id (select, só quando criteria_type = nivel_alcancado), active e sort_order. Explicar que as automáticas são concedidas sozinhas quando um pedido é pago.
   - Botão "Conceder manualmente": escolher profissional e conquista, chamando RPC admin_grant_achievement(p_user_id, p_achievement_id).
4. Resgates (reward_redemptions): mostrar kind do prêmio, campanha (campaign_id) e shipping_address formatado. Status possíveis: solicitado, aprovado, agendado, enviado, entregue, recusado ("agendado" para viagens e eventos).
```

## No app do CLIENTE (cole no AI Studio, depois da Fase 2b)

```text
Atualize a tela Rewards. Não crie tabelas.
- Prêmios: separar em duas abas. "Resgatar agora" = rewards com delivery_mode 'resgate' (botão Resgatar abre um formulário de endereço e chama RPC redeem_reward(p_reward_id, p_shipping_address jsonb)). "Prêmios da campanha" = delivery_mode 'campanha' (sem botão; texto "Entregue no fim da campanha para quem fechar no nível X").
- Ícone por kind: placa, trofeu, viagem, certificado, evento etc. Viagens e troféus com destaque visual dourado.
- Mostrar a campanha atual no topo (nome, período, banner) via RPC public_campaign().
- Nova seção "Minhas campanhas" via RPC my_campaign_history(): campanha, nível final, ranking e números.
- Conquistas: selo colorido se o usuário tem (user_achievements), cinza se não, com o critério escrito (ex.: "10 indicados que compraram").
```

## No SITE público (cole no AI Studio)

```text
Na página /rewards, use os novos campos de public_rewards(): cada prêmio tem kind, delivery_mode e highlight. Mostre um ícone por tipo (placa, troféu, viagem, certificado, evento, kit), destaque em dourado os prêmios com highlight = true, e uma etiqueta "Fim da campanha" quando delivery_mode = 'campanha'. No topo, mostre a campanha atual via RPC public_campaign() (nome, descrição, banner, período); se vier nula, esconda o bloco.
```
