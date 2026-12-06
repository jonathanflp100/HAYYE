# Site público (vitrine da marca + prêmios do Rewards)

Cole o bloco abaixo inteiro num TERCEIRO app do Google AI Studio.
Antes: rodar `supabase/02_site_publico.sql`.

```text
Crie o site público institucional da HAYYE, marca de saúde integrativa (suplementos, conteúdo e acompanhamento). Português do Brasil, moeda R$. É um site de vitrine: NÃO tem login, carrinho nem checkout. Todo botão de compra ou cadastro leva para o app (PWA).

STACK: React + TypeScript + Vite + Tailwind + React Router + react-helmet-async (title, description e Open Graph por página) + framer-motion (animações suaves ao rolar). Supabase via VITE_SUPABASE_URL e VITE_SUPABASE_ANON_KEY, só leitura anônima. VITE_APP_URL = endereço do app PWA.

VISUAL (igual ao app): verde floresta #163A2B, verde médio #24533F, dourado #C9A35A (gradiente #D9B872 -> #B98E45 nos botões), creme #F6EFE3, branco quente #FBF8F2. Títulos em Cormorant Garamond ou Playfair Display, textos em Inter. Fotografia natural, folhas botânicas, muito espaço em branco, aparência premium. Responsivo: desktop e celular.

LINK DE INDICAÇÃO: se a URL do site tiver ?ref=CODIGO, salvar no localStorage e acrescentar ?ref=CODIGO em TODOS os links para o app. Assim, quem chega pelo link de um indicador continua vinculado a ele ao se cadastrar.

DADOS (o banco já existe; não crie tabelas)
- Produtos: RPC get_catalog() (para visitante já devolve só o preço público). Usar name, slug, description, images, badge, category_name, public_price. NUNCA mostrar preço profissional.
- Categorias: tabela categories.
- Rewards: RPC public_rewards() devolve, por nível: tier_name, tier_order, tier_icon, min_purchases, min_new_buyers, min_repurchase_clients e rewards (jsonb com name, description, image_url).
- Histórias: view testimonials_site (title, body, product_name, display_name, media_paths, media_type, is_featured). Mídias: signed URL do bucket testimonials.
- Conteúdos: tabela contents (published = true): title, cover_url, description, category, kind, youtube_url.
- Equipe: tabela care_professionals (active = true): name, photo_url, specialty, credentials, bio.
- Textos editáveis: tabela app_settings, chaves site_hero_title, site_hero_subtitle, site_about, site_doctor_bio, app_url, support_whatsapp (value é jsonb com string). Se vier vazio, usar um texto padrão.
- Formulário: insert na tabela site_leads { name, email, phone, interest ('contato'|'profissional'|'parceria'|'consulta'), message, ref_code }.

PÁGINAS
1. Início: hero com o título e subtítulo das configurações, mockup do app em celular e botões "Baixar o app" e "Conhecer produtos". Faixa com os 4 pilares (Produtos, Acompanhamento, Conteúdos, Comunidade), produtos em destaque (is_featured), bloco da Dra. Maryanne, prévia dos prêmios do Rewards, 3 histórias em destaque, seção "Como instalar o app" (Android e iPhone) e CTA final.
2. Produtos: grade com filtro por categoria e busca. Página de cada produto (/produtos/:slug) com galeria, descrição, composição, modo de uso, preço público, botão "Comprar no app" e aviso "Este produto não substitui orientação profissional".
3. Indique e ganhe (/indique): explicação simples e honesta. Qualquer cliente pode indicar, ganha comissão sobre as compras pagas de quem indicou diretamente, e o vínculo é para sempre. Mostrar o exemplo: "Você indica a Ana: ganha nas compras da Ana. A Ana indica o João: quem ganha é a Ana, não você." Destacar que NÃO é marketing multinível e NÃO há ganho sobre indicados de indicados. Não prometer valores de ganho. Botão "Pegar meu link no app".
4. HAYYE Rewards (/rewards): página de destaque, a mais bonita do site. Explicar que é o programa de reconhecimento exclusivo para profissionais de saúde aprovados. Mostrar os níveis de public_rewards() como uma escada (Bronze, Prata, Ouro, Diamante) com medalhas douradas e diamante azul, as metas de cada nível nos 3 pilares (cota de compras, novos indicados compradores e clientes que recompraram) e os prêmios de cada nível em cards com imagem. Informar que metas e prêmios valem conforme a campanha vigente. Botão "Sou profissional: quero participar", que abre o formulário com interest = 'profissional'.
5. Para profissionais (/profissionais): benefícios (preço profissional, Rewards, conteúdos), como funciona a aprovação e formulário de interesse.
6. Histórias (/historias): galeria em grade com filtro por produto. Aviso: "Experiências individuais. Resultados variam e não substituem avaliação profissional."
7. Conteúdos (/conteudos): vídeos e receitas com player do YouTube incorporado (youtube-nocookie).
8. Dra. Maryanne e equipe (/sobre): bio, credenciais, a metodologia e a equipe de care_professionals. Botão "Agendar pelo app".
9. Contato (/contato): formulário (site_leads) e botão de WhatsApp com support_whatsapp.
10. Páginas legais: Termos de uso e Política de privacidade (texto provisório marcado como "em revisão jurídica").

GERAL: menu fixo com logo HAYYE e botão dourado "Baixar o app", rodapé com links, redes sociais e aviso de saúde. Skeletons enquanto carrega, estados vazios elegantes (ex.: "Prêmios da campanha em breve"). Nada de produto ou prêmio fixo no código: tudo vem do Supabase. sitemap.xml e robots.txt.
```
