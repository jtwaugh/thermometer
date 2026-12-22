// home.mjs on Vercel, for the page. api/mcp.mjs answers the AI apps.
import {ready, store} from '../r2.mjs';
import {makeHomes} from '../home.mjs';

const {handle} = makeHomes({store});
export default {fetch: request => ready ? handle(request) : Response.json({error: 'AI apps aren’t set up here'}, {status: 503})};
