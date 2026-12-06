# App PWA — Fase 1 (base, loja, pedidos, perfil)

Cole o bloco abaixo inteiro, de uma vez, num app NOVO do Google AI Studio (Build).
Antes: rodar `supabase/01_schema.sql` e configurar `VITE_SUPABASE_URL` e `VITE_SUPABASE_ANON_KEY`.

```text
Você vai criar o HAYYE, um PWA (Progressive Web App) instalável no celular, de saúde integrativa: loja de suplementos, indicações com comissão direta, acompanhamento e conteúdos. Idioma: português do Brasil. Moeda: R$.

STACK OBRIGATÓRIA
- React + TypeScript + Vite + Tailwind CSS.
- vite-plugin-pwa: manifest.webmanifest (name "HAYYE", short_name "HAYYE", display "standalone", theme_color "#163A2B", background_color "#F6EFE3", ícones 192, 512 e maskable), service worker com cache do app shell e tela offline amigável.
- Meta tags para iPhone (apple-mobile-web-app-capable, apple-touch-icon, status bar).
- Banner "Instalar app" usando o evento beforeinstallprompt; no iPhone, mostrar a instrução "Compartilhar > Adicionar à Tela de Início".
- Backend: Supabase (@supabase/supabase-js). Ler VITE_SUPABASE_URL e VITE_SUPABASE_ANON_KEY das variáveis de ambiente. Criar src/lib/supabase.ts.
- React Router com rotas protegidas. Layout mobile-first, largura máxima de 480px, centralizado no desktop.

IDENTIDADE VISUAL (seguir fielmente)
- Verde floresta #163A2B (cabeçalhos, botões principais), verde médio #24533F, dourado #C9A35A (destaques; botão Entrar com gradiente #D9B872 -> #B98E45), creme #F6EFE3 (fundo dos cards), branco quente #FBF8F2.
- Títulos em fonte serifada elegante (Cormorant Garamond ou Playfair Display), textos em Inter.
- Cards com cantos de 20px, sombra suave, ícones finos (lucide-react). Folhas botânicas como decoração sutil.
- Barra inferior fixa com 5 itens: Início, Meu cuidado, Loja, Indicações, Mais.
- "Mais" abre uma tela com: Rewards (só aparece para profissional aprovado), Conteúdos, Assistente, HAYYE Care, Histórias, Perfil e Ajuda.

REGRAS DE NEGÓCIO (o app NUNCA calcula preço nem comissão; só exibe o que o banco devolve)
- Perfis: 'profissional', 'indicado' e 'avulso'. Preço reduzido só para profissional com professional_status = 'aprovado'.
- Indicação: cada usuário tem um referral_code. Cada indicado tem um único indicador direto, permanente. Não existe multinível. O app nunca mostra "rede" nem "níveis".
- O preço é calculado no servidor pelas funções get_catalog() e create_order().

BANCO (já existe no Supabase; não crie tabelas nem migrations)
- profiles: id, full_name, email, phone, birth_date, country, city, role, professional_status, referral_code, referred_by, is_admin, account_status, created_at.
- categories: id, name, slug, sort_order.
- RPC get_catalog(p_category uuid default null, p_search text default null): devolve id, sku, name, slug, description, ingredients, usage_info, category_id, category_name, images (text[]), badge, is_featured, is_new, stock, public_price, effective_price, is_professional_price (boolean).
- RPC create_order(p_items jsonb, p_address jsonb, p_coupon text default null): p_items = [{"product_id": uuid, "qty": int}]. Devolve { order_id, total }. O servidor recalcula tudo.
- orders: id, number, user_id, status ('pagamento_pendente','pago','em_separacao','enviado','entregue','cancelado','devolvido'), subtotal, discount, shipping, total, price_tier, address (jsonb), tracking_code, created_at.
- order_items: order_id, product_name, qty, unit_price, line_total.
- order_status_history: order_id, from_status, to_status, changed_at (para a linha do tempo do pedido).
- addresses: id, user_id, label, cep, street, number, complement, district, city, state, is_default.
- notifications: id, user_id, title, body, read_at, created_at (sininho no cabeçalho com contador de não lidas).
- RPC request_professional(p_profession text, p_council text, p_registration text, p_document_path text): envia o pedido de aprovação.
- Storage: bucket público 'product-images'; bucket privado 'professional-docs' (pasta = id do usuário).

TELAS
1. Splash/Boas-vindas: logo HAYYE, "Saúde integrativa. Vida plena.", foto de fundo, botões Entrar (dourado) e Criar conta (contorno), link "Precisa de ajuda?".
2. Cadastro: nome, e-mail, telefone, data de nascimento, país, cidade, senha e aceite obrigatório dos Termos e da Política de Privacidade (links para telas de texto). Campo "Código de indicação (opcional)", preenchido automaticamente quando o link tiver ?ref=CODIGO (salvar o ref no localStorage ao abrir qualquer página). Enviar no supabase.auth.signUp, em options.data: { full_name, phone, birth_date, country, city, ref_code, terms_accepted_at }. O banco cria o perfil e o vínculo de indicação sozinho.
3. Login e Recuperar senha (resetPasswordForEmail + tela de nova senha).
4. Início: "Olá, {primeiro nome}!", card "Seu acompanhamento" (anel de progresso com placeholder), banner de produtos "Bem-estar de dentro para fora", carrossel "Conteúdos para você" (placeholder) e atalhos.
5. Loja: busca, chips de categoria (Todos + categories), grade de 2 colunas com selo (Mais vendido/Lançamento, vindo de badge), nome e preço efetivo. Quando for preço profissional, mostrar o preço público riscado e a etiqueta "Preço profissional". O botão Comprar adiciona ao carrinho.
6. Produto: galeria, descrição, composição, modo de uso oficial, estoque, quantidade e adicionar ao carrinho. Aviso fixo: "Este produto não substitui orientação profissional."
7. Carrinho (estado local salvo no localStorage, só product_id e qty): itens, quantidades, campo de cupom e subtotal calculado a partir de get_catalog (apenas para exibir).
8. Checkout: escolher ou cadastrar endereço (busca de CEP pelo ViaCEP), resumo e botão Finalizar pedido, que chama create_order e usa o total devolvido. Depois chamar a Edge Function 'mp-checkout' com { order_id } e redirecionar para a URL de pagamento recebida. Se a função ainda não existir (erro 404), mostrar a tela "Pedido recebido! Aguardando pagamento" com o número do pedido.
9. Meus pedidos: lista com status em badges coloridos, linha do tempo do pedido e código de rastreio.
10. Perfil: dados, endereços e categoria atual. Botão "Sou profissional de saúde" com formulário (profissão, conselho, número de registro e upload do documento em professional-docs/{user_id}/), que chama request_professional; mostrar o status pendente/aprovado/recusado. Preferências de notificação e botão Sair.
11. Telas "Em breve" elegantes para: Meu cuidado, Indicações, Rewards, Conteúdos, Assistente, HAYYE Care e Histórias.

QUALIDADE
- Estados de carregamento (skeleton), erro e vazio em todas as listas.
- Toasts de sucesso e erro. Formatação em reais com Intl.NumberFormat('pt-BR', { style: 'currency', currency: 'BRL' }).
- Código organizado em src/pages, src/components, src/hooks e src/lib. Tipos em src/types.ts.
- Nenhum produto fixo no código: tudo vem do Supabase. Se o Supabase não estiver configurado, mostrar uma tela explicando quais variáveis faltam.
```
