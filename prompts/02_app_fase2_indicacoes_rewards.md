# App PWA — Fase 2 (Indicações e Rewards)

Cole no MESMO app da Fase 1, um prompt por vez, só depois que o anterior estiver funcionando e salvo no GitHub.

## 2a — Indicações

```text
Substitua a tela "Em breve" de Indicações pelo módulo completo. Não crie tabelas.
- Topo: card verde com o código do usuário (profiles.referral_code), botão Copiar link (https://{domínio}/?ref=CODIGO), botão Compartilhar (navigator.share, com texto pronto para WhatsApp) e QR Code do link (biblioteca qrcode.react), com opção de baixar o QR em PNG.
- Resumo via RPC my_referral_summary(): total_referrals, buyers, commission_pending, commission_available, commission_paid. Mostrar em 3 cards: Pendente, Disponível, Pago.
- "Meus indicados diretos" via RPC my_referrals(): first_name, joined_at, has_purchased, orders_count. Mostrar só primeiro nome e data. Nunca mostrar indicados dos indicados.
- Extrato: select na tabela commissions (o RLS já filtra para o usuário): created_at, amount, percent, base_amount, status ('pendente','aprovada','disponivel','paga','estornada'), available_at. Filtro por status e mês.
- Botão Solicitar saque (habilitado quando commission_available > 0): formulário com tipo e chave Pix, chama RPC request_payout(p_pix_key_type, p_pix_key). Lista de saques da tabela commission_payouts.
- Bloco fixo "Como funciona": você ganha comissão sobre as compras pagas das pessoas que você indicou diretamente, para sempre. Não existe ganho sobre indicados de indicados.
```

## 2b — HAYYE Rewards (só profissionais)

```text
Crie a tela Rewards, visível apenas quando profile.role = 'profissional' e professional_status = 'aprovado' (senão, redirecionar para Mais).
- Dados via RPC my_rewards_progress(): devolve { campaign_name, period_start, period_end, current_tier, next_tier, overall_percent, pillars: [{ key: 'compras'|'indicacoes'|'recompras', label, value, target, percent }] }.
- Topo: troféu e "Seu nível atual: Ouro", barra dourada com overall_percent "da meta geral".
- Três barras de pilar: Cota de compras (R$), Novos indicados compradores, Clientes que recompraram.
- "Suas conquistas": tabela achievements com user_achievements (selo colorido se conquistado, cinza se não).
- "Próxima conquista": card com next_tier e o que falta em cada pilar.
- Catálogo de prêmios: tabela rewards (nome, imagem, nível mínimo, estoque). Botão Resgatar chama RPC redeem_reward(p_reward_id). Histórico em reward_redemptions com status.
- Visual igual ao mockup: medalhas douradas, níveis Bronze, Prata, Ouro, Diamante (ícone de diamante azul).
```
